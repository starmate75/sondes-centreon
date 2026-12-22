#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_repartition.sh
# Description : Repère les applications Kubernetes redondantes dont toutes les
#               répliques tournent sur le même nœud ou dans la même zone : la
#               redondance n'existe que sur le papier
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_repartition.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-E <valeur>] [-T <valeur>] [-c <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le planificateur ne garantit pas la répartition sans contrainte explicite.
# Après une maintenance, toutes les répliques se retrouvent souvent sur le
# premier nœud revenu : la panne de ce nœud arrête alors tout le service.
#
# Droits de lecture du compte (RBAC) : pods, nodes
#
# Contrôles :
#   - charge d'au moins deux répliques en service, toutes dans le même domaine
#     → WARNING, ou CRITICAL si elle correspond à -c
#   - cluster ou domaine unique : rien à répartir, OK
#   - DaemonSets et Jobs : ignorés
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Répartition entre zones :
#   ./check_k8s_repartition.sh -T topology.kubernetes.io/zone
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_repartition]=/usr/lib/nagios/plugins/check_k8s_repartition.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

kubeconfig=""
contexte=""
espace=""
exclusion=""
domaine="kubernetes.io/hostname"
critique=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -T  Étiquette de nœud qui délimite une panne (défaut kubernetes.io/hostname ;
      zone : topology.kubernetes.io/zone)
  -c  Expression régulière des charges à passer en CRITICAL (défaut : WARNING
      pour toutes)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:T:c:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        T) domaine="$OPTARG" ;;
        c) critique="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Répartition des répliques"
options_kube=()
[[ -n "$kubeconfig" ]] && options_kube+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte" ]] && options_kube+=(--context "$contexte")
portee=(--all-namespaces)
[[ -n "$espace" ]] && portee=(-n "$espace")
journal_kube=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_kube"' EXIT
etat=$OK
problemes=()
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Lit le cluster dans la variable nommée $1 ; ensuite : arguments de kubectl.
# Appelée hors sous-shell pour que ses exit terminent la sonde. Avec
# facultatif=1, un type d'objet absent du cluster rend 1 au lieu de conclure
lire_kube() {
    local contenu_lu erreur_lue motif_lu retour_lu reste_lu=$((BUDGET - SECONDS))
    (( reste_lu < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    (( reste_lu > delai )) && reste_lu=$delai
    contenu_lu=$(timeout "$reste_lu" kubectl "${options_kube[@]}" "${@:2}" 2>"$journal_kube")
    retour_lu=$?
    if (( retour_lu == 0 )); then
        printf -v "$1" '%s' "$contenu_lu"
        return 0
    fi
    (( retour_lu == 124 )) && { echo "CRITICAL - ${prefixe} : API du cluster sans réponse en ${reste_lu} s"; exit $CRITICAL; }
    erreur_lue=$(grep -vE '^(Warning|[EWI][0-9]{4}) ?' "$journal_kube" | tail -1)
    erreur_lue=${erreur_lue:-$(tail -1 "$journal_kube")}
    motif_lu=$erreur_lue
    erreur_lue=$(sed 's/^Error from server ([A-Za-z]*): //' <<< "$erreur_lue" | tr '|' '/' | cut -c1-160)
    case $motif_lu in
        *"have a resource type"*|*"could not find the requested resource"*|*"(NotFound)"*|*"not found"*)
            [[ "${facultatif:-0}" == "1" ]] && return 1
            echo "UNKNOWN - ${prefixe} : absent de ce cluster (${erreur_lue})"; exit $UNKNOWN ;;
        *orbidden*|*nauthorized*|*"must be logged in"*|*"provide credentials"*)
            echo "UNKNOWN - ${prefixe} : droits insuffisants (${erreur_lue})"; exit $UNKNOWN ;;
        *localhost:8080*|*"no such file"*|*"does not exist"*|*"permission denied"*|*"error loading config"*)
            echo "UNKNOWN - ${prefixe} : kubeconfig absent ou illisible par $(id -un) (${erreur_lue})"; exit $UNKNOWN ;;
        *"unable to handle the request"*)
            echo "CRITICAL - ${prefixe} : le service qui fournit ces données au cluster est arrêté (${erreur_lue})"; exit $CRITICAL ;;
        *"unknown flag"*|*"invalid argument"*)
            echo "UNKNOWN - ${prefixe} : ${erreur_lue}"; exit $UNKNOWN ;;
    esac
    echo "CRITICAL - ${prefixe} : cluster injoignable (${erreur_lue})"
    exit $CRITICAL
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets (emoji) sont retirés : la base Centreon
# en utf8mb3 refuserait la sortie entière
conclure() {
    local -a noms=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

lire_kube pods get pods "${portee[@]}" --field-selector status.phase=Running -o json
lire_kube noeuds get nodes -o json
domaines=$(jq --arg domaine "$domaine" '[.items[] | select(.spec.unschedulable != true) | .metadata.labels[$domaine] // empty] | unique | length' <<< "$noeuds")
(( domaines == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun nœud disponible ne porte l'étiquette ${domaine}"; exit $UNKNOWN; }
(( domaines == 1 )) && conclure "un seul domaine « ${domaine} » disponible, rien à répartir"
total=0; groupees=0
while IFS="$SEP" read -r nom repliques distincts lieu; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    (( distincts > 1 )) && continue
    groupees=$((groupees + 1)); gravite=$WARNING
    [[ -n "$critique" && "$nom" =~ $critique ]] && gravite=$CRITICAL
    signaler $gravite "${nom} : ${repliques} répliques toutes sur ${lieu}"
done < <(jq -rn --arg domaine "$domaine" '
    input as $pods | input as $noeuds
    | ([$noeuds.items[] | {key: .metadata.name, value: (.metadata.labels[$domaine] // .metadata.name)}] | from_entries) as $lieux
    | [$pods.items[] | select(.metadata.deletionTimestamp == null) | .metadata as $m | ($m.ownerReferences // [])[0] | select(. != null and (.kind | test("^(DaemonSet|Job|Node)$") | not))
       | {nom: ($m.namespace + "/" + (if .kind == "ReplicaSet" and $m.labels["pod-template-hash"] then (.name | rtrimstr("-" + $m.labels["pod-template-hash"])) else .name end)), uid: .uid, m: $m}]
    | [$pods.items[] | {key: .metadata.uid, value: .spec.nodeName}] as $ou | ($ou | from_entries) as $ou
    | group_by(.uid)[] | select(length > 1) | ([.[] | $lieux[$ou[.m.uid]] // "?"] | unique) as $l
    | [.[0].nom, length, ($l | length), $l[0]] | map(tostring) | join("\u001f")' <<< "${pods}${noeuds}")
wait $! || lecture_ratee
mesure charges_redondantes "$total"
mesure charges_groupees "$groupees" "" 1
conclure "${total} charge(s) redondante(s), toutes réparties"
