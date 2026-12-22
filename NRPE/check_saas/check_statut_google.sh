#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_statut_google.sh
# Description : Surveille les incidents publics de Google Cloud ou de Google
#               Workspace, filtrés sur les produits et les régions utilisés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_statut_google.sh [-x <valeur>] [-P <valeur>]
#               [-s <valeur>] [-r <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Google publie tous ses incidents, clos compris, dans un même fichier. La
# sonde ne retient que ceux qui n'ont pas de date de fin.
#
# Contrôles :
#   - incident ouvert, interruption (SERVICE_OUTAGE) ou gravité haute →
#     CRITICAL
#   - incident ouvert, perturbation (SERVICE_DISRUPTION) → WARNING ; simple
#     information : comptée
#   - fichier injoignable → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Google Workspace, messagerie et fichiers :
#   ./check_statut_google.sh -P workspace -s 'Gmail|Drive|Meet'
#
#   Google Cloud à Paris :
#   ./check_statut_google.sh -r 'europe-west9|global'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_statut_google.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

relais=""
plateforme="cloud"
produits=""
regions=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -P  Plateforme : cloud ou workspace (défaut cloud)
  -s  Expression régulière des produits suivis, par exemple 'Gmail|Drive'
      (défaut : tous)
  -r  Expression régulière des régions Google Cloud suivies, par exemple
      'europe-west9|global'
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

while getopts "x:P:s:r:t:h" opt; do
    case $opt in
        x) relais="$OPTARG" ;;
        P) plateforme="$OPTARG" ;;
        s) produits="$OPTARG" ;;
        r) regions="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="État Google"
options_curl=(-L --compressed --max-redirs 3 -A "sonde-supervision")
[[ -n "$relais" ]] && options_curl+=(--proxy "$relais")
etat=$OK
problemes=(); critiques_vus=0
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Fonctions jq : date ISO en secondes, puis âge de cette date. jq 1.6 se décale d'une
# heure en été si le fuseau n'est pas UTC
export TZ=UTC
readonly DATES='def instant: (capture("^(?<j>[0-9]{4}-[0-9]{2}-[0-9]{2})([T ](?<h>[0-9]{2}:[0-9]{2})(?<s>:[0-9]{2})?([.][0-9]+)?)? ?(Z|UTC|(?<g>[+-])(?<o>[0-9]{2}):?(?<m>[0-9]{2}))?$") | ((.j + "T" + (.h // "00:00") + (.s // ":00") + "Z") | fromdateiso8601) - (if .g then ((.o | tonumber) * 3600 + (.m | tonumber) * 60) * (if .g == "+" then 1 else -1 end) else 0 end)); def age: (now - instant) | floor;'

# Interroge une route et range le corps dans la variable nommée $2 ; code HTTP
# dans code_http. Appelée hors sous-shell pour que ses exit terminent la sonde.
# $3 : codes HTTP tolérés en plus de 200 ; ensuite : arguments curl
appel() {
    local contenu_appel retour_appel reste_appel=$((BUDGET - SECONDS))
    (( reste_appel < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    (( reste_appel > delai )) && reste_appel=$delai
    contenu_appel=$(curl -s -S --max-time "$reste_appel" "${options_curl[@]}" -w '\n%{http_code}' "${@:4}" "${base_url}$1" 2>&1)
    retour_appel=$?
    if (( retour_appel != 0 )); then
        echo "UNKNOWN - ${prefixe} : source injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $UNKNOWN
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    # Une page d'erreur HTML n'apprend rien : seul son titre est gardé
    if [[ "$contenu_appel" == *"<html"* ]]; then contenu_appel=$(tr '\n' ' ' <<< "$contenu_appel" | sed -n 's:.*<title>\([^<]*\)</title>.*:\1:p'); fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403|429) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), quota de la source épuisé ou accès fermé"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, argument ou droits à vérifier"; exit $UNKNOWN ;;
        *) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $UNKNOWN ;;
    esac
}

# Comme appel, mais exige une réponse JSON
appel_json() {
    appel "$@"
    jq -e 'type' <<< "${!2}" >/dev/null 2>&1 && return 0
    echo "UNKNOWN - ${prefixe} : réponse illisible sur ${1%%\?*} (JSON attendu)"
    exit $UNKNOWN
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING. Les CRITICAL passent en tête de la sortie, qui
# n'affiche que les dix premiers problèmes
signaler() {
    local -a gravites=(0 1 3 2)
    (( gravites[$1] > gravites[etat] )) && etat=$1
    if (( $1 == CRITICAL )); then
        problemes=("${problemes[@]:0:critiques_vus}" "$2" "${problemes[@]:critiques_vus}")
        critiques_vus=$((critiques_vus + 1))
    else
        problemes+=("$2")
    fi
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

case $plateforme in
    cloud) base_url="https://status.cloud.google.com" ;;
    workspace) base_url="https://www.google.com/appsstatus/dashboard" ;;
    http*) base_url=$plateforme ;;
    *) echo "UNKNOWN - Plateforme inconnue : ${plateforme} (cloud ou workspace)"; exit $UNKNOWN ;;
esac
[[ "$plateforme" == "workspace" ]] && prefixe="État Google Workspace"
[[ "$plateforme" == "cloud" ]] && prefixe="État Google Cloud"
appel_json /incidents.json incidents
# Le fichier garde les incidents clos : vide, il n'est pas crédible
jq -e 'type == "array" and length > 0' <<< "$incidents" >/dev/null || lecture_ratee
total=0; suivis=0
while IFS="$SEP" read -r nature gravite depuis noms lieux titre; do
    [[ -z "$nature" ]] && continue
    total=$((total + 1))
    if [[ -n "$produits" ]] && ! grep -qiE -- "$produits" <<< "$noms"; then continue; fi
    if [[ -n "$regions" && -n "$lieux" ]] && ! grep -qiE -- "$regions" <<< "$lieux"; then continue; fi
    suivis=$((suivis + 1)); texte="${titre} (${noms:0:80}), depuis $(duree "$depuis")"
    if [[ "$nature" == "SERVICE_OUTAGE" || "$gravite" == "high" ]]; then signaler $CRITICAL "$texte"
    elif [[ "$nature" != "SERVICE_INFORMATION" ]]; then signaler $WARNING "$texte"; fi
done < <(jq -r "$DATES"'.[] | select((.end // "") == "") | [(.status_impact // .most_recent_update.status // "INCONNU"), (.severity // ""), (.begin | age), ([.affected_products[]?.title] | join(", ")), ([.currently_affected_locations[]? | .id + " " + .title] | join(", ")), ((.external_desc // "") | gsub("[*][*][A-Za-z ]+[*][*]"; "") | gsub("[\n\t ]+"; " ") | ltrimstr(" ") | .[0:130])] | map(tostring) | join("\u001f")' <<< "$incidents")
wait $! || lecture_ratee
mesure incidents_ouverts "$total"
mesure incidents_suivis "$suivis" "" 1
conclure "aucun incident sur le périmètre suivi (${total} ouvert(s) chez Google)"
