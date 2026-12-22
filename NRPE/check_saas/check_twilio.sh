#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_twilio.sh
# Description : Suit le solde d'un compte Twilio et la part de SMS non remis
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_twilio.sh [-u <valeur>] [-x <valeur>] [-w <n>] [-c <n>]
#               [-r <n>] [-m <n>] [-M] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Compte vide, plus de SMS : ni codes de connexion pour les clients, ni alertes
# pour l'astreinte. Et l'alerte de supervision qui devait le dire partait par
# SMS.
#
# Contrôles :
#   - solde < -w / -c (défaut 20 / 5)
#   - part de SMS non remis du jour et de la veille ≥ -r % (défaut 10), à
#     partir de -m envois, sur les mille derniers → WARNING, avec le code
#     d'erreur le plus fréquent
#
# Fichier d'identifiants (-C, défaut /etc/centreon/twilio_credentials.conf) :
# Account SID :
#   TWILIO_COMPTE="ACxxxxxxxxxxxx"
# Auth Token :
#   TWILIO_JETON="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Solde seul :
#   ./check_twilio.sh -w 50 -c 10 -M
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_twilio.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://api.twilio.com"
relais=""
solde_warning=20
solde_critical=5
part_echecs=10
minimum=10
sans_messages=0
fichier_creds="/etc/centreon/twilio_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut https://api.twilio.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -w  Solde avant WARNING, dans la devise du compte (défaut 20)
  -c  Solde avant CRITICAL (défaut 5)
  -r  Part de SMS non remis dans les derniers envois avant WARNING, en %
      (défaut 10)
  -m  Envois en dessous desquels la part n'est pas jugée (défaut 10)
  -M  Ne contrôler que le solde
  -C  Fichier d'identifiants (défaut /etc/centreon/twilio_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

while getopts "u:x:w:c:r:m:MC:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        w) solde_warning="$OPTARG" ;;
        c) solde_critical="$OPTARG" ;;
        r) part_echecs="$OPTARG" ;;
        m) minimum="$OPTARG" ;;
        M) sans_messages=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in solde_warning solde_critical part_echecs minimum delai; do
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
for variable in TWILIO_COMPTE TWILIO_JETON; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="Twilio"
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

# Ajoute un compte et son mot de passe à la configuration curl : le secret
# n'apparaît jamais dans la liste des processus
compte_curl() {
    local texte="$1:$2"
    texte=${texte//\\/\\\\}
    printf 'user = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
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

compte_curl "$TWILIO_COMPTE" "$TWILIO_JETON"

base_compte="/2010-04-01/Accounts/${TWILIO_COMPTE}"
appel_json "${base_compte}/Balance.json" compte
IFS="$SEP" read -r solde devise < <(jq -r '[.balance, .currency] | map(tostring) | join("\u001f")' <<< "$compte")
wait $! || lecture_ratee
[[ "$solde" =~ ^-?[0-9.]+$ ]] || lecture_ratee
if LC_ALL=C awk -v s="$solde" -v c="$solde_critical" 'BEGIN { exit !(s < c) }'; then signaler $CRITICAL "solde de ${solde} ${devise} (minimum ${solde_critical})"
elif LC_ALL=C awk -v s="$solde" -v w="$solde_warning" 'BEGIN { exit !(s < w) }'; then signaler $WARNING "solde de ${solde} ${devise} (minimum ${solde_warning})"; fi
perfdata+="'solde'=${solde};${solde_warning}:;${solde_critical}: "
texte=""
if (( sans_messages == 0 )); then
    appel_json "${base_compte}/Messages.json?PageSize=1000&DateSent%3E=$(date -u -d yesterday +%F)" messages
    IFS="$SEP" read -r envois echecs code < <(jq -r '[.messages[] | select(.direction != "inbound")] as $m | [$m[] | select(.status == "failed" or .status == "undelivered")] as $e
        | [($m | length), ($e | length), ([$e[].error_code | select(. != null)] | group_by(.) | max_by(length) | .[0]? // "")] | map(tostring) | join("\u001f")' <<< "$messages")
    wait $! || lecture_ratee
    part=0; (( envois > 0 )) && part=$((echecs * 100 / envois))
    if (( envois >= ${minimum%.*} )); then comparer "$part" "$part_echecs" "" "${part} % de SMS non remis, ${echecs} sur ${envois}${code:+ (surtout erreur ${code})}"; fi
    mesure sms_envoyes "$envois"
    mesure part_non_remise "$part" "%" "$part_echecs"
    texte=", ${envois} SMS depuis hier dont ${echecs} non remis"
fi
conclure "solde de ${solde} ${devise}${texte}"
