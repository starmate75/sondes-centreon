#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_telegram_bot.sh
# Description : Vérifie qu'un robot Telegram répond et que son webhook délivre
#               les messages : erreurs récentes, messages en attente
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_telegram_bot.sh [-u <valeur>] [-x <valeur>] [-a <n>]
#               [-f <n>] [-W <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un certificat expiré côté serveur suffit : Telegram garde les messages en
# attente vingt-quatre heures, puis les perd. L'erreur n'est visible que dans
# cette réponse de l'API. Un webhook remplacé révèle un jeton volé, ou une
# copie de test lancée avec le jeton de production.
#
# Contrôles :
#   - erreur de livraison depuis moins de -f minutes (défaut 30) → CRITICAL,
#     avec le motif
#   - messages en attente ≥ -a (défaut 50) → WARNING
#   - webhook absent ou différent de -W (facultatif) → CRITICAL
#
# Fichier d'identifiants (-C, défaut /etc/centreon/telegram_credentials.conf) :
# Jeton donné par @BotFather :
#   TELEGRAM_JETON="000000:xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôler aussi l'adresse du webhook :
#   ./check_telegram_bot.sh -W '^https://robot\.exemple\.com/'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_telegram_bot.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://api.telegram.org"
relais=""
attente_max=50
fenetre=30
webhook=""
fichier_creds="/etc/centreon/telegram_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut
      https://api.telegram.org)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -a  Messages en attente avant WARNING (défaut 50)
  -f  Ancienneté d'une erreur de livraison à signaler, en minutes (défaut 30)
  -W  Adresse attendue pour le webhook (expression régulière, facultatif)
  -C  Fichier d'identifiants (défaut /etc/centreon/telegram_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

while getopts "u:x:a:f:W:C:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        a) attente_max="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        W) webhook="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in attente_max fenetre delai; do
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
[[ -n "${TELEGRAM_JETON:-}" ]] || { echo "UNKNOWN - TELEGRAM_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

base_url="${url%/}"
prefixe="Robot Telegram"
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

# Le jeton fait partie de l'adresse : elle passe par la configuration curl pour
# ne pas apparaître dans la liste des processus. $1 : méthode, $2 : variable
appel_telegram() {
    local lu
    printf 'url = "%s/bot%s/%s"\n' "$base_url" "${TELEGRAM_JETON//[^A-Za-z0-9:_-]/}" "$1" > "$config_curl"
    lu=$(curl -s -S "${options_curl[@]}" 2>&1) || { echo "UNKNOWN - ${prefixe} : source injoignable ($(sed -n 's/^curl: ([0-9]*) //p' <<< "$lu" | head -1 | cut -c1-140))"; exit $UNKNOWN; }
    [[ "$(jq -r '.ok' <<< "$lu" 2>/dev/null)" == "true" ]] || { echo "UNKNOWN - ${prefixe} : refus de Telegram ($(jq -r '.description // "réponse illisible"' <<< "$lu" 2>/dev/null | cut -c1-140))"; exit $UNKNOWN; }
    printf -v "$2" '%s' "$lu"
}
appel_telegram getMe robot
appel_telegram getWebhookInfo etat_webhook
IFS="$SEP" read -r adresse en_attente age_erreur motif < <(jq -r '.result | [(.url // ""), (.pending_update_count // 0), (if .last_error_date then (now - .last_error_date | floor) else "" end), (.last_error_message // "")] | map(tostring) | join("\u001f")' <<< "$etat_webhook")
wait $! || lecture_ratee
prefixe="Robot Telegram @$(jq -r '.result.username' <<< "$robot")"
[[ -n "$age_erreur" ]] && (( age_erreur < ${fenetre%.*} * 60 )) && signaler $CRITICAL "messages non livrés il y a $(duree "$age_erreur") : ${motif}"
[[ -n "$webhook" && ! "$adresse" =~ $webhook ]] && signaler $CRITICAL "webhook ${adresse:-absent} au lieu de ${webhook}"
comparer "$en_attente" "$attente_max" "" "${en_attente} message(s) en attente"
mesure messages_en_attente "$en_attente" "" "$attente_max"
mode="lecture directe, sans webhook"; [[ -n "$adresse" ]] && mode="webhook sans erreur récente"
conclure "${mode}, ${en_attente} message(s) en attente"
