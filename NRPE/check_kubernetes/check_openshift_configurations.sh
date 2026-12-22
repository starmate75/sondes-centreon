#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_openshift_configurations.sh
# Description : Surveille l'application des configurations système aux nœuds
#               d'un cluster OpenShift ou OKD (MachineConfigPool) : nœud
#               dégradé, déploiement bloqué ou groupe en pause
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_openshift_configurations.sh [-k <valeur>] [-K <valeur>]
#               [-E <valeur>] [-m <n>] [-p <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# OpenShift met à jour le système de ses nœuds un par un, par groupes. Un seul
# nœud qui refuse la nouvelle configuration arrête tout le groupe, et la mise à
# jour du cluster avec lui.
#
# Un groupe mis en pause ne reçoit plus non plus le renouvellement des
# certificats du kubelet : au bout d'un an, ses nœuds ne rejoignent plus le
# cluster.
#
# Droits de lecture du compte (RBAC) : machineconfigpools
# (machineconfiguration.openshift.io)
#
# Contrôles :
#   - groupe dégradé → CRITICAL, avec le message du nœud fautif
#   - nœuds indisponibles au-delà du nombre toléré par le groupe → WARNING
#   - mise à jour d'un groupe plus longue que -m minutes (défaut 120) → WARNING
#   - groupe en pause avec une configuration en attente depuis -p jours (défaut
#     7) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Grands groupes de nœuds :
#   ./check_openshift_configurations.sh -m 360
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_openshift_configurations]=/usr/lib/nagios/plugins/check_openshift_configurations.sh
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
minutes=120
jours_pause=7
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -m  Durée d'une mise à jour des nœuds avant WARNING, en minutes (défaut 120)
  -p  Durée de retard d'un groupe en pause avant WARNING, en jours (défaut 7)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:E:m:p:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
        p) jours_pause="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in minutes jours_pause delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Configurations OpenShift"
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

# Fonctions jq : nom complet d'un objet, une de ses conditions, message raccourci
readonly CONDITIONS='def nom: (if .metadata.namespace then .metadata.namespace + "/" else "" end) + .metadata.name; def cond(t): ([.status.conditions[]? | select(.type == t)] | first) // {status: "", reason: "", message: ""}; def court: (. // "") | tostring | gsub("[\n\t ]+"; " ") | .[0:140];'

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

lire_kube donnees get machineconfigpools.machineconfiguration.openshift.io -o json
total=0; noeuds=0; a_jour=0
while IFS="$SEP" read -r nom degrade texte en_cours depuis pause machines jour indisponibles toleres; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); noeuds=$((noeuds + machines)); a_jour=$((a_jour + jour))
    [[ "$degrade" == "True" ]] && { signaler $CRITICAL "groupe ${nom} dégradé : ${texte}"; continue; }
    if [[ "$pause" == "true" ]]; then
        (( jour < machines )) && comparer "$((depuis / 86400))" "$jours_pause" "" "groupe ${nom} en pause, configuration en attente depuis $(duree "$depuis")"
        continue
    fi
    [[ "$en_cours" == "True" ]] && comparer "$((depuis / 60))" "$minutes" "" "groupe ${nom} en cours de mise à jour depuis $(duree "$depuis") (${jour} nœud(s) sur ${machines})"
    (( indisponibles > toleres )) && signaler $WARNING "groupe ${nom} : ${indisponibles} nœud(s) indisponible(s)"
done < <(jq -r "${DATES}${CONDITIONS}"'.items[] | cond("Degraded") as $d | cond("Updating") as $m | cond("Updated") as $u
    | ((.spec.maxUnavailable // 1) as $x | if ($x | type) == "string" then ((($x | rtrimstr("%") | tonumber) * (.status.machineCount // 0) / 100) | ceil) else $x end) as $toleres
    | [.metadata.name, $d.status, ((if cond("NodeDegraded").status == "True" then cond("NodeDegraded").message else $d.message end) | court), $m.status, ((if .spec.paused then $u.lastTransitionTime else $m.lastTransitionTime end) | age), (.spec.paused == true),
       (.status.machineCount // 0), (.status.updatedMachineCount // 0), (.status.unavailableMachineCount // 0), $toleres] | map(tostring) | join("\u001f")' <<< "$donnees")
wait $! || lecture_ratee
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun groupe de nœuds trouvé"; exit $UNKNOWN; }
mesure groupes "$total"
mesure noeuds "$noeuds"
mesure noeuds_a_jour "$a_jour"
conclure "${total} groupe(s), ${a_jour} nœud(s) à jour sur ${noeuds}"
