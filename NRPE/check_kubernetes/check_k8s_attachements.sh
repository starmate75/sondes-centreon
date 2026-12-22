#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_attachements.sh
# Description : Surveille l'attachement des volumes aux nœuds Kubernetes :
#               attachement ou détachement en échec, et volume retenu par un
#               nœud qui n'existe plus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_attachements.sh [-k <valeur>] [-K <valeur>]
#               [-E <valeur>] [-w <n>] [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Après la perte d'un nœud, un volume peut rester attaché à la machine morte :
# le pod de remplacement attend sans fin, avec pour seul indice un événement «
# Multi-Attach error » vite effacé.
#
# Droits de lecture du compte (RBAC) : volumeattachments, nodes
#
# Contrôles :
#   - volume attaché à un nœud disparu du cluster → CRITICAL
#   - attachement ou détachement en erreur, ou inabouti depuis -w / -c minutes
#     (défaut 10 / 30), avec le message du pilote
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Un seul pilote de stockage à ignorer :
#   ./check_k8s_attachements.sh -E 'nfs'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_attachements]=/usr/lib/nagios/plugins/check_k8s_attachements.sh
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
exclusion=""
minutes=10
minutes_critical=30
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -w  Durée d'un attachement inabouti avant WARNING, en minutes (défaut 10)
  -c  Durée d'un attachement inabouti avant CRITICAL, en minutes (défaut 30)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:E:w:c:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) minutes="$OPTARG" ;;
        c) minutes_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in minutes minutes_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Attachements de volumes"
options_kube=()
[[ -n "$kubeconfig" ]] && options_kube+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte" ]] && options_kube+=(--context "$contexte")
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

# Fonction jq : âge d'une date Kubernetes, en secondes. jq 1.6 se décale d'une
# heure en été si le fuseau n'est pas UTC
export TZ=UTC
readonly DATES='def age: if . == null then 0 else (now - (sub("[.][0-9]+"; "") | fromdateiso8601)) | floor end;'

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

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
}

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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

lire_kube donnees get volumeattachments -o json
lire_kube noeuds get nodes -o json
total=0; suspens=0
while IFS="$SEP" read -r nom volume noeud connu depuis sens erreur; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "${volume} ${nom}" =~ $exclusion ]] && continue
    total=$((total + 1))
    if [[ "$connu" != "true" ]]; then suspens=$((suspens + 1)); signaler $CRITICAL "${volume} encore attaché à ${noeud}, nœud disparu"; continue; fi
    [[ -z "$sens" ]] && continue
    suspens=$((suspens + 1))
    comparer "$((depuis / 60))" "$minutes" "$minutes_critical" "${sens} de ${volume} sur ${noeud} inabouti depuis $(duree "$depuis")${erreur:+ : ${erreur}}"
done < <(jq -rn "$DATES"'
    input as $attaches | input as $noeuds | ([$noeuds.items[].metadata.name]) as $connus
    | $attaches.items[]
    | [.metadata.name, "\(.spec.source.persistentVolumeName // "volume intégré") (\(.spec.attacher))", .spec.nodeName, (.spec.nodeName as $n | $connus | index($n) != null),
       ((.metadata.deletionTimestamp // .metadata.creationTimestamp) | age),
       (if .metadata.deletionTimestamp then "détachement" elif .status.attached != true then "attachement" else "" end),
       ((if .metadata.deletionTimestamp then .status.detachError.message else .status.attachError.message end) // "" | gsub("\n"; " ") | .[0:120])]
    | map(tostring) | join("\u001f")' <<< "${donnees}${noeuds}")
wait $! || lecture_ratee
mesure attachements "$total"
mesure attachements_en_suspens "$suspens" "" 1
conclure "${total} volume(s) attaché(s), aucun en suspens"
