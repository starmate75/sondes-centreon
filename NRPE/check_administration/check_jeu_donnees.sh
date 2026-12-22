#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_jeu_donnees.sh
# Description : Vérifie qu'un jeu de données de data.gouv.fr est toujours
#               publié, à jour, et que ses fichiers se téléchargent
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_jeu_donnees.sh <jeu> [-u <valeur>] [-x <valeur>]
#               [-j <n>] [-f <valeur>] [-n <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un traitement qui s'appuie sur des données publiques continue de tourner avec
# un fichier périmé quand le producteur s'arrête. Utile aussi au producteur,
# pour savoir que sa publication automatique ne part plus.
#
# Contrôles :
#   - dernière mise à jour plus vieille que -j jours, ou que le rythme annoncé
#     → WARNING
#   - un des -n fichiers les plus récents (défaut 10) signalé indisponible par
#     data.gouv.fr → CRITICAL
#   - jeu retiré, archivé ou privé → CRITICAL ; introuvable → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_jeu_donnees.sh sites-indisponibles
#
#   Mise à jour quotidienne exigée :
#   ./check_jeu_donnees.sh sites-indisponibles -j 2 -f geojson
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_jeu_donnees.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://www.data.gouv.fr"
relais=""
jours=""
format=""
recents=10
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <jeu> [options]

  <jeu>  Identifiant du jeu de données, tel qu'il figure dans son adresse
        (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut
      https://www.data.gouv.fr)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -j  Âge maximal de la dernière mise à jour, en jours (défaut : rythme annoncé
      par le producteur)
  -f  Ne contrôler que les fichiers de ce format, par exemple csv
  -n  Nombre de fichiers contrôlés, les plus récents d'abord (défaut 10)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:j:f:n:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        f) format="$OPTARG" ;;
        n) recents="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Identifiant du jeu de données : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<jeu> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in jours recents delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="Jeu de données ${hote}"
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

[[ "$hote" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "UNKNOWN - Identifiant invalide : ${hote}"; exit $UNKNOWN; }
appel_json "/api/1/datasets/${hote}/" reponse "404 410"
[[ "$code_http" == "404" ]] && { echo "UNKNOWN - ${prefixe} : introuvable sur data.gouv.fr"; exit $UNKNOWN; }
[[ "$code_http" == "410" ]] && { echo "CRITICAL - ${prefixe} : jeu supprimé par son producteur"; exit $CRITICAL; }
IFS="$SEP" read -r titre age rythme retire respecte < <(jq -r "$DATES"'[.title, (.last_update | age), (.frequency // "unknown"), ((.archived // .deleted // "") | tostring), (.quality.update_fulfilled_in_time | tostring)] | map(tostring) | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
[[ -n "$retire" ]] && signaler $CRITICAL "jeu archivé ou supprimé par son producteur"
if [[ -n "$jours" ]]; then
    (( age > ${jours%.*} * 86400 )) && signaler $WARNING "dernière mise à jour il y a $(duree "$age") (maximum ${jours} j)"
elif [[ "$respecte" == "false" ]]; then signaler $WARNING "dernière mise à jour il y a $(duree "$age"), rythme annoncé non tenu (${rythme})"; fi
fichiers=0; absents=0
while IFS="$SEP" read -r nom disponible; do
    [[ -z "$nom" ]] && continue
    fichiers=$((fichiers + 1))
    [[ "$disponible" == "false" ]] && { absents=$((absents + 1)); signaler $CRITICAL "fichier indisponible : ${nom}"; }
done < <(jq -r --arg format "$format" --argjson nombre "${recents%.*}" '[.resources[] | select($format == "" or (.format // "" | ascii_downcase) == ($format | ascii_downcase))] | sort_by(.last_modified // "") | reverse | .[0:$nombre][] | [((.title // .url) | .[0:80] | . + ""), (if (.extras // {}) | has("check:available") then .extras["check:available"] else "" end | tostring)] | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
(( fichiers == 0 )) && signaler $CRITICAL "aucun fichier${format:+ au format ${format}}"
mesure age_mise_a_jour "$((age / 86400))" "j" "$jours"
mesure fichiers "$fichiers"
mesure fichiers_indisponibles "$absents" "" "" 1
conclure "« ${titre:0:80} » mis à jour il y a $(duree "$age"), ${fichiers} fichier(s) récent(s) disponible(s)"
