#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_brevo.sh
# Description : Suit un compte Brevo (ex Sendinblue) : crédits d'envoi
#               restants, rebonds, blocages et plaintes sur les courriels
#               transactionnels
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_brevo.sh [-u <valeur>] [-x <valeur>] [-w <n>] [-c <n>]
#               [-r <n>] [-R <n>] [-j <n>] [-m <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# À zéro crédit, les courriels de confirmation et de mot de passe oublié ne
# partent plus, sans erreur visible sur le site. Trop de rebonds, et Brevo
# suspend le compte.
#
# Contrôles :
#   - crédits restants < -w / -c (défaut 1000 / 100) ; offre illimitée : non
#     jugé
#   - part de rebonds définitifs et de blocages ≥ -r / -R (défaut 5 / 10 %)
#   - plainte pour courrier indésirable → comptée
#
# Fichier d'identifiants (-C, défaut /etc/centreon/brevo_credentials.conf) :
# Clé d'API v3 :
#   BREVO_CLE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Offre gratuite, 300 envois par jour :
#   ./check_brevo.sh -w 60 -c 10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_brevo.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://api.brevo.com"
relais=""
credits_warning=1000
credits_critical=100
part_rebonds=5
rebonds_critical=10
jours=1
minimum=20
fichier_creds="/etc/centreon/brevo_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut https://api.brevo.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -w  Crédits restants avant WARNING (défaut 1000)
  -c  Crédits restants avant CRITICAL (défaut 100)
  -r  Part de rebonds et de blocages avant WARNING, en % (défaut 5)
  -R  Part de rebonds et de blocages avant CRITICAL, en % (défaut 10)
  -j  Durée observée, en jours, aujourd'hui compris (défaut 1)
  -m  Envois en dessous desquels la part n'est pas jugée (défaut 20)
  -C  Fichier d'identifiants (défaut /etc/centreon/brevo_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

while getopts "u:x:w:c:r:R:j:m:C:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        w) credits_warning="$OPTARG" ;;
        c) credits_critical="$OPTARG" ;;
        r) part_rebonds="$OPTARG" ;;
        R) rebonds_critical="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        m) minimum="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in credits_warning credits_critical part_rebonds rebonds_critical jours minimum delai; do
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
[[ -n "${BREVO_CLE:-}" ]] || { echo "UNKNOWN - BREVO_CLE absent de ${fichier_creds}"; exit $UNKNOWN; }

base_url="${url%/}"
prefixe="Brevo"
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

entete_curl "api-key: ${BREVO_CLE}"

appel_json /v3/account compte
jq -e '.plan | type == "array"' <<< "$compte" >/dev/null || lecture_ratee
credits=$(jq -r '[.plan[]? | select(.creditsType == "sendLimit") | .credits | select(. != null)] | if length > 0 then add else "" end' <<< "$compte")
texte="offre sans limite d'envoi"
if [[ -n "$credits" ]]; then
    if (( ${credits%.*} < ${credits_critical%.*} )); then signaler $CRITICAL "${credits} crédit(s) d'envoi restant(s) (minimum ${credits_critical})"
    elif (( ${credits%.*} < ${credits_warning%.*} )); then signaler $WARNING "${credits} crédit(s) d'envoi restant(s) (minimum ${credits_warning})"; fi
    perfdata+="'credits'=${credits};${credits_warning}:;${credits_critical}:;0 "
    texte="${credits} crédit(s)"
fi
appel_json "/v3/smtp/statistics/aggregatedReport?startDate=$(date -d "-$((${jours%.*} > 0 ? ${jours%.*} - 1 : 0)) days" +%F)&endDate=$(date +%F)" bilan
jq -e 'has("requests")' <<< "$bilan" >/dev/null || lecture_ratee
IFS="$SEP" read -r envois rejets plaintes < <(jq -r '[(.requests // 0), ((.hardBounces // 0) + (.blocked // 0) + (.invalid // 0)), (.spamReports // 0)] | map(tostring) | join("\u001f")' <<< "$bilan")
wait $! || lecture_ratee
part=$(LC_ALL=C awk -v a="$rejets" -v b="$envois" 'BEGIN { printf "%.1f", (b > 0 ? a * 100 / b : 0) }')
(( envois >= ${minimum%.*} )) && comparer "$part" "$part_rebonds" "$rebonds_critical" "${part} % de rebonds et de blocages, ${rejets} sur ${envois}"
mesure envois "$envois"
mesure part_rejetee "$part" "%" "$part_rebonds" "$rebonds_critical"
mesure plaintes "$plaintes"
conclure "${texte}, ${envois} envoi(s) en ${jours} j, ${part} % rejetés, ${plaintes} plainte(s)"
