#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cloudflare_erreurs.sh
# Description : Mesure la part d'erreurs 5xx servies aux visiteurs d'un site
#               placé derrière Cloudflare, y compris quand le serveur d'origine
#               ne répond plus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_cloudflare_erreurs.sh <zone> [-u <valeur>]
#               [-x <valeur>] [-w <n>] [-c <n>] [-f <n>] [-m <n>] [-C <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Les journaux du serveur ne montrent pas les erreurs 521 à 524 : elles
# signifient justement que Cloudflare n'a pas pu lui parler. Ici, c'est ce que
# reçoivent les visiteurs qui est compté.
#
# Les chiffres sont échantillonnés par Cloudflare et arrivent avec quelques
# minutes de retard.
#
# Contrôles :
#   - part d'erreurs 5xx sur -f minutes (défaut 15) ≥ -w / -c (défaut 1 / 5 %)
#   - code le plus fréquent donné dans la sortie
#   - moins de -m requêtes (défaut 50) : part non jugée
#
# Fichier d'identifiants (-C, défaut /etc/centreon/cloudflare_credentials.conf)
# :
# Jeton d'API ; autorisation Zone > Analytics > Lecture :
#   CLOUDFLARE_JETON="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_cloudflare_erreurs.sh 0123456789abcdef0123456789abcdef
#
#   Sur une heure :
#   ./check_cloudflare_erreurs.sh 0123456789abcdef0123456789abcdef -f 60 -w 0.5 -c 2
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_cloudflare_erreurs.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://api.cloudflare.com"
relais=""
part_warning=1
part_critical=5
fenetre=15
minimum=50
fichier_creds="/etc/centreon/cloudflare_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <zone> [options]

  <zone>  Identifiant de la zone Cloudflare, 32 caractères (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut
      https://api.cloudflare.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -w  Part d'erreurs 5xx avant WARNING, en % (défaut 1)
  -c  Part d'erreurs 5xx avant CRITICAL, en % (défaut 5)
  -f  Durée observée, en minutes (défaut 15)
  -m  Requêtes en dessous desquelles la part n'est pas jugée (défaut 50)
  -C  Fichier d'identifiants (défaut /etc/centreon/cloudflare_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:w:c:f:m:C:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        w) part_warning="$OPTARG" ;;
        c) part_critical="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        m) minimum="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Identifiant de la zone Cloudflare : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<zone> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in part_warning part_critical fenetre minimum delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi
[[ -n "${CLOUDFLARE_JETON:-}" ]] || { echo "UNKNOWN - CLOUDFLARE_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

base_url="${url%/}"
prefixe="Erreurs Cloudflare ${hote}"
options_curl=(-L --compressed --max-redirs 3 -A "sonde-supervision")
[[ -n "$relais" ]] && options_curl+=(--proxy "$relais")
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=(); critiques_vus=0
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Ajoute un en-tête HTTP à la configuration curl : le secret n'apparaît jamais
# dans la liste des processus
entete_curl() {
    local texte=${1//\\/\\\\}
    printf 'header = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
}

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
        401|403|429) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), identifiants ou quota à vérifier"; exit $UNKNOWN ;;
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

entete_curl "Authorization: Bearer ${CLOUDFLARE_JETON}"

[[ "$hote" =~ ^[0-9a-f]{32}$ ]] || { echo "UNKNOWN - Identifiant de zone invalide : ${hote}"; exit $UNKNOWN; }
prefixe="Erreurs Cloudflare"
requete=$(jq -nc --arg zone "$hote" --arg debut "$(date -u -d "-${fenetre%.*} minutes" +%FT%TZ)" --arg fin "$(date -u +%FT%TZ)" '{query: "query($zone: string, $debut: Time, $fin: Time) { viewer { zones(filter: {zoneTag: $zone}) { httpRequestsAdaptiveGroups(limit: 1000, filter: {datetime_geq: $debut, datetime_lt: $fin, requestSource: \"eyeball\"}) { count dimensions { edgeResponseStatus } } } } }", variables: {zone: $zone, debut: $debut, fin: $fin}}')
appel_json /client/v4/graphql reponse "" -H "Content-Type: application/json" --data "$requete"
erreur=$(jq -r '[.errors[]? | .message] | join(", ") | .[0:150]' <<< "$reponse")
[[ -n "$erreur" ]] && { echo "UNKNOWN - ${prefixe} : requête refusée (${erreur//|//})"; exit $UNKNOWN; }
jq -e '.data.viewer.zones[0]' <<< "$reponse" >/dev/null || { echo "UNKNOWN - ${prefixe} : zone inconnue ou hors du jeton"; exit $UNKNOWN; }
IFS="$SEP" read -r requetes erreurs frequent < <(jq -r '.data.viewer.zones[0].httpRequestsAdaptiveGroups as $g | [$g[] | select(.dimensions.edgeResponseStatus >= 500)] as $e
    | [([$g[].count] | add // 0), ([$e[].count] | add // 0), (if ($e | length) > 0 then ($e | max_by(.count) | "HTTP \(.dimensions.edgeResponseStatus), \(.count) fois") else "" end)] | map(tostring) | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
part=$(LC_ALL=C awk -v a="$erreurs" -v b="$requetes" 'BEGIN { printf "%.2f", (b > 0 ? a * 100 / b : 0) }')
if (( requetes >= ${minimum%.*} )); then comparer "$part" "$part_warning" "$part_critical" "${part} % d'erreurs 5xx en ${fenetre} min, ${erreurs} sur ${requetes} requêtes (surtout ${frequent})"; fi
mesure requetes "$requetes"
mesure part_erreurs "$part" "%" "$part_warning" "$part_critical"
conclure "${part} % d'erreurs 5xx sur ${requetes} requête(s) en ${fenetre} min"
