#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_uptimerobot.sh
# Description : Remonte l'état des sites surveillés de l'extérieur par
#               UptimeRobot, et leur disponibilité sur trente jours
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_uptimerobot.sh [-u <valeur>] [-x <valeur>]
#               [-n <valeur>] [-d <n>] [-P] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le point de vue de l'extérieur, qui reste juste quand la ligne Internet du
# poller tombe. Un moniteur mis en pause pendant une maintenance et oublié est
# le cas le plus fréquent de site non surveillé.
#
# Contrôles :
#   - site en panne (état 9) → CRITICAL ; semblant en panne (état 8) → WARNING
#   - moniteur en pause → WARNING, sauf avec -P
#   - disponibilité sur trente jours < -d % (facultatif) → WARNING
#
# Fichier d'identifiants (-C, défaut
# /etc/centreon/uptimerobot_credentials.conf) :
# Clé d'API en lecture seule :
#   UPTIMEROBOT_CLE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Engagement de 99,9 % :
#   ./check_uptimerobot.sh -d 99.9 -n '^www\.'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_uptimerobot.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://api.uptimerobot.com"
relais=""
nom=""
disponibilite=""
pause_admise=0
fichier_creds="/etc/centreon/uptimerobot_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut
      https://api.uptimerobot.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -n  Expression régulière sur le nom des moniteurs (défaut : tous)
  -d  Disponibilité sur trente jours sous laquelle passer en WARNING, en %
      (facultatif)
  -P  Ne pas signaler les moniteurs en pause
  -C  Fichier d'identifiants (défaut
      /etc/centreon/uptimerobot_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

while getopts "u:x:n:d:PC:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        n) nom="$OPTARG" ;;
        d) disponibilite="$OPTARG" ;;
        P) pause_admise=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in disponibilite delai; do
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
[[ -n "${UPTIMEROBOT_CLE:-}" ]] || { echo "UNKNOWN - UPTIMEROBOT_CLE absent de ${fichier_creds}"; exit $UNKNOWN; }

base_url="${url%/}"
prefixe="UptimeRobot"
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

printf 'data = "api_key=%s"\n' "${UPTIMEROBOT_CLE//[^A-Za-z0-9_-]/}" >> "$config_curl"

decalage=0; total=0; minimum=100; faibles=()
while :; do
    appel_json /v2/getMonitors reponse "" --data "format=json&limit=50&offset=${decalage}&custom_uptime_ratios=30"
    [[ "$(jq -r '.stat' <<< "$reponse")" == "ok" ]] || { echo "UNKNOWN - ${prefixe} : clé refusée ($(jq -r '.error.message // "sans motif"' <<< "$reponse"))"; exit $UNKNOWN; }
    while IFS="$SEP" read -r libelle statut part; do
        [[ -z "$libelle" ]] && continue
        [[ -n "$nom" && ! "$libelle" =~ $nom ]] && continue
        total=$((total + 1))
        case $statut in
            9) signaler $CRITICAL "${libelle} en panne" ;;
            8) signaler $WARNING "${libelle} semble en panne" ;;
            0) (( pause_admise == 0 )) && signaler $WARNING "${libelle} en pause" ; continue ;;
        esac
        [[ "$part" =~ ^[0-9.]+$ ]] || continue
        LC_ALL=C awk -v a="$part" -v b="$minimum" 'BEGIN { exit !(a < b) }' && minimum=$part
        [[ -n "$disponibilite" ]] && LC_ALL=C awk -v a="$part" -v b="$disponibilite" 'BEGIN { exit !(a < b) }' && faibles+=("${libelle} ${part} %")
    done < <(jq -r '.monitors[] | [.friendly_name, .status, (.custom_uptime_ratio // "")] | map(tostring) | join("\u001f")' <<< "$reponse")
    wait $! || lecture_ratee
    decalage=$((decalage + 50))
    (( decalage >= $(jq '.pagination.total // 0' <<< "$reponse") )) && break
done
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun moniteur ne correspond"; exit $UNKNOWN; }
(( ${#faibles[@]} > 0 )) && signaler $WARNING "${#faibles[@]} site(s) sous ${disponibilite} % de disponibilité sur 30 j : $(printf '%s, ' "${faibles[@]:0:4}" | sed 's/, $//')"
mesure moniteurs "$total"
mesure anomalies "${#problemes[@]}" "" 1
perfdata+="'disponibilite_minimale'=${minimum}%;${disponibilite:+${disponibilite}:};;0;100 "
conclure "${total} moniteur(s) au vert, disponibilité minimale de ${minimum} % sur 30 j"
