#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_eco2mix.sh
# Description : Suit le réseau électrique français en temps réel (RTE éCO2mix)
#               : intensité carbone, consommation et écart avec la prévision
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_eco2mix.sh [-u <valeur>] [-x <valeur>] [-w <n>]
#               [-c <n>] [-m <n>] [-e <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'électricité française émet de 10 à 100 g de CO2 par kWh selon l'heure et la
# saison : de quoi placer les traitements lourds au bon moment. Une
# consommation bien au-dessus de la prévision annonce un réseau tendu.
#
# Contrôles :
#   - intensité carbone ≥ -w / -c (défaut 80 / aucun)
#   - consommation ≥ -m, ou éloignée de la prévision du jour de plus de -e %
#     (défaut 10) → WARNING
#   - données vieilles de plus de deux heures → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Grand froid :
#   ./check_eco2mix.sh -m 85000 -e 5
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_eco2mix.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://odre.opendatasoft.com"
relais=""
co2_warning=80
co2_critical=""
consommation_max=""
ecart=10
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut
      https://odre.opendatasoft.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -w  Intensité carbone avant WARNING, en gCO2/kWh (défaut 80)
  -c  Intensité carbone avant CRITICAL, en gCO2/kWh (facultatif)
  -m  Consommation nationale avant WARNING, en MW (facultatif ; record : 102
      000)
  -e  Écart avec la prévision avant WARNING, en % (défaut 10)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

while getopts "u:x:w:c:m:e:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        w) co2_warning="$OPTARG" ;;
        c) co2_critical="$OPTARG" ;;
        m) consommation_max="$OPTARG" ;;
        e) ecart="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in co2_warning co2_critical consommation_max ecart delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="éCO2mix"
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

appel_json /api/explore/v2.1/catalog/datasets/eco2mix-national-tr/records reponse "" -G --data-urlencode "limit=1" --data-urlencode "order_by=date_heure desc" --data-urlencode "where=consommation is not null and taux_co2 is not null"
IFS="$SEP" read -r age co2 consommation prevision nucleaire renouvelable echanges < <(jq -r "$DATES"'.results[0] | [(.date_heure | age), .taux_co2, .consommation, (.prevision_j // 0), .nucleaire, ((.eolien // 0) + (.solaire // 0) + (.hydraulique // 0) + (.bioenergies // 0)), (.ech_physiques // 0)] | map(tostring) | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
[[ -z "$co2" ]] && { echo "UNKNOWN - ${prefixe} : aucune mesure"; exit $UNKNOWN; }
(( age > 7200 )) && signaler $UNKNOWN "dernière mesure il y a $(duree "$age")"
comparer "$co2" "$co2_warning" "$co2_critical" "intensité carbone de ${co2} g/kWh"
[[ -n "$consommation_max" ]] && comparer "$consommation" "$consommation_max" "" "consommation nationale de ${consommation} MW"
if (( prevision > 0 )); then
    difference=$(((consommation - prevision) * 100 / prevision))
    (( ${difference#-} >= ${ecart%.*} )) && signaler $WARNING "consommation à ${difference} % de la prévision (${consommation} MW au lieu de ${prevision})"
fi
sens="export"; (( echanges > 0 )) && sens="import"
mesure intensite_carbone "$co2" "" "$co2_warning" "$co2_critical"
mesure consommation "$consommation" "" "$consommation_max"
mesure nucleaire "$nucleaire"
mesure renouvelable "$renouvelable"
conclure "${co2} g de CO2 par kWh, consommation ${consommation} MW, nucléaire ${nucleaire} MW, renouvelable ${renouvelable} MW, ${sens} de ${echanges#-} MW"
