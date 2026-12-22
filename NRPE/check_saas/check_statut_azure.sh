#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_statut_azure.sh
# Description : Surveille les incidents publics de Microsoft Azure, filtrés sur
#               les régions et les services utilisés, sans compte Azure
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_statut_azure.sh [-u <valeur>] [-x <valeur>]
#               [-f <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le flux public d'Azure ne contient que les incidents étendus ; il est vide le
# reste du temps. Un incident limité à quelques abonnements n'apparaît que dans
# Service Health, sur le portail.
#
# Contrôles :
#   - incident correspondant au filtre → CRITICAL
#   - incident hors filtre : compté
#   - flux dont la date de génération a plus de 24 h → UNKNOWN : il n'est plus
#     alimenté
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Régions françaises et services mondiaux :
#   ./check_statut_azure.sh -f 'France|Global|Entra|Front Door'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_statut_azure.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://azure.status.microsoft"
relais=""
filtre=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut
      https://azure.status.microsoft)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -f  Expression régulière cherchée dans le titre et le texte des incidents
      (défaut : tous)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

while getopts "u:x:f:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }

base_url="${url%/}"
prefixe="État Azure"
options_curl=(-L --compressed --max-redirs 3 -A "sonde-supervision")
[[ -n "$relais" ]] && options_curl+=(--proxy "$relais")
etat=$OK
problemes=(); critiques_vus=0
perfdata=""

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

appel /en-us/status/feed/ flux
grep -q '<rss' <<< "$flux" || { echo "UNKNOWN - ${prefixe} : réponse illisible (flux RSS attendu)"; exit $UNKNOWN; }
genere=$(sed -n 's:.*<lastBuildDate>\(.*\)</lastBuildDate>.*:\1:p' <<< "$flux" | head -1)
genere=$(date -d "${genere/ Z/ UTC}" +%s 2>/dev/null) || genere=0
age_flux=$(($(date +%s) - genere))
(( age_flux > 86400 )) && signaler $UNKNOWN "flux plus alimenté depuis $(duree "$age_flux")"
total=0; suivis=0
while IFS="$SEP" read -r titre texte; do
    [[ -z "$titre" ]] && continue
    total=$((total + 1))
    if [[ -n "$filtre" ]] && ! grep -qiE -- "$filtre" <<< "${titre} ${texte}"; then continue; fi
    suivis=$((suivis + 1)); signaler $CRITICAL "${titre:0:160}"
done < <(tr '\r\n' '  ' <<< "$flux" | sed 's:<item[ >]:\n&:g' | sed -n "s/<item.*<title>\(.*\)<\/title>.*<description>\(.*\)<\/description>.*/\1${SEP}\2/p" | sed 's/<!\[CDATA\[//g; s/\]\]>//g; s/&lt;[^&]*&gt;//g; s/&amp;/\&/g')
mesure incidents_azure "$total"
mesure incidents_suivis "$suivis" "" 1
conclure "aucun incident sur le périmètre suivi (${total} en cours chez Azure)"
