#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_hue_temperature.sh
# Description : Vérifie les températures des capteurs Hue (plage crit-min/warn-min/warn-max/crit-max)
# Version     : 4.7
# Modif       : 4.7 : motifs de case entre guillemets
# Usage       : ./check_hue_temperature.sh -H <bridge_ip> [-T <api_token>]
#               [-i <sensor_id>]
#               [--crit-min <val>] [--warn-min <val>]
#               [--warn-max <val>] [--crit-max <val>]
#               [-l] (liste les capteurs avec leurs IDs)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Lister les capteurs disponibles :
#   ./check_hue_temperature.sh -H 192.0.2.225 -l
#
#   Vérification avec plage de température (18-26°C normal) :
#   ./check_hue_temperature.sh -H 192.0.2.225 --crit-min 14 --warn-min 17 --warn-max 27 --crit-max 30
#
#   Vérification d'un capteur spécifique :
#   ./check_hue_temperature.sh -H 192.0.2.225 -i 3 --warn-min 18 --warn-max 26
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_hue_temperature.sh -H $_SERVICEHUEIP$ --crit-min $_SERVICECRITMIN$ --warn-min $_SERVICEWARNMIN$ --warn-max $_SERVICEWARNMAX$ --crit-max $_SERVICECRITMAX$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_hue_temperature]=/usr/lib/nagios/plugins/check_hue_temperature.sh -H $ARG1$ -T $ARG2$ --crit-min $ARG3$ --warn-min $ARG4$ --warn-max $ARG5$ --crit-max $ARG6$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_hue_temperature -a $_SERVICEHUEIP$ $_SERVICEHUETOKEN$ $_SERVICECRITMIN$ $_SERVICEWARNMIN$ $_SERVICEWARNMAX$ $_SERVICECRITMAX$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_hue_temperature : /usr/lib/nagios/plugins/check_hue_temperature.sh -H $ARG1$ -T $ARG2$ --crit-min $ARG3$ --warn-min $ARG4$ --warn-max $ARG5$ --crit-max $ARG6$
#   Commande Centreon :
#   check_hue_temperature!$_SERVICEHUEIP$!$_SERVICEHUETOKEN$!$_SERVICECRITMIN$!$_SERVICEWARNMIN$!$_SERVICEWARNMAX$!$_SERVICECRITMAX$
#
# =============================================================================
# =============================================================================

# ── Codes de retour Nagios/Centreon ───────────────────────────────────────────
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

# ── Initialisation des variables ──────────────────────────────────────────────
BRIDGE_IP=""
API_TOKEN=""
SENSOR_ID=""
LIST_MODE=false
CRIT_MIN=""
WARN_MIN=""
WARN_MAX=""
CRIT_MAX=""

# ── Nettoyage des fichiers temporaires à la sortie ────────────────────────────
TMP_MAC_MAP=""
LOCK_FILE=""
# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

nettoyage() {
    [[ -n "${TMP_MAC_MAP:-}" && -f "$TMP_MAC_MAP" ]] && rm -f "$TMP_MAC_MAP"
    [[ -n "${LOCK_FILE:-}" ]] && rmdir "${LOCK_FILE}" 2>/dev/null || true
}
trap nettoyage EXIT

usage() {
    echo "Usage : $0 -H <bridge_ip> [-T <api_token>] [-i <id>] [--crit-min <v>] [--warn-min <v>] [--warn-max <v>] [--crit-max <v>] [-l]"
    echo ""
    echo "  -H          Adresse IP du bridge Hue"
    echo "  -T          Token API Hue (défaut : TOKEN_HUE de /etc/centreon/hue_credentials.conf)"
    echo "  -i          ID numérique du capteur (voir -l)"
    echo "  --crit-min  Seuil CRITICAL bas  (ex: 16)"
    echo "  --warn-min  Seuil WARNING bas   (ex: 18)"
    echo "  --warn-max  Seuil WARNING haut  (ex: 20)"
    echo "  --crit-max  Seuil CRITICAL haut (ex: 22)"
    echo "  -l          Liste les capteurs disponibles"
    echo ""
    echo "  Plage OK : entre warn-min et warn-max"
    echo "  Plage WARNING : entre crit-min et warn-min, ou entre warn-max et crit-max"
    echo "  Plage CRITICAL : en dessous de crit-min, ou au dessus de crit-max"
    exit $STATE_UNKNOWN
}

# Lecture des arguments (mix getopts + manuel pour les --long)
while [[ $# -gt 0 ]]; do
    case "$1" in
        -H) BRIDGE_IP="$2"; shift 2 ;;
        -T) API_TOKEN="$2"; shift 2 ;;
        -i) SENSOR_ID="$2"; shift 2 ;;
        -l) LIST_MODE=true; shift ;;
        -h) usage ;;
        --crit-min) CRIT_MIN="$2"; shift 2 ;;
        --warn-min) WARN_MIN="$2"; shift 2 ;;
        --warn-max) WARN_MAX="$2"; shift 2 ;;
        --crit-max) CRIT_MAX="$2"; shift 2 ;;
        *) shift ;;
    esac
done

# Sans -T, la clé vient du fichier : elle n'apparaît pas dans la liste des processus
if [[ -z "${API_TOKEN:-}" && -r /etc/centreon/hue_credentials.conf ]]; then
    # shellcheck source=/dev/null
    source /etc/centreon/hue_credentials.conf
    API_TOKEN="${TOKEN_HUE:-}"
fi
if [[ -z "$BRIDGE_IP" || -z "$API_TOKEN" ]]; then
    echo "UNKNOWN - Adresse du bridge (-H) ou clé Hue manquante (-T, ou TOKEN_HUE dans /etc/centreon/hue_credentials.conf)"
    usage
fi

if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - jq n'est pas installé sur ce système"
    exit $STATE_UNKNOWN
fi

# Vérification de la cohérence des seuils
if [[ -n "$CRIT_MIN" && -n "$WARN_MIN" && -n "$WARN_MAX" && -n "$CRIT_MAX" ]]; then
    if ! LC_ALL=C awk -v a="$CRIT_MIN" -v b="$WARN_MIN" -v c="$WARN_MAX" -v d="$CRIT_MAX" \
         'BEGIN { exit !(a + 0 < b + 0 && b + 0 < c + 0 && c + 0 < d + 0) }'; then
        echo "UNKNOWN - Seuils incohérents : crit-min(${CRIT_MIN}) < warn-min(${WARN_MIN}) < warn-max(${WARN_MAX}) < crit-max(${CRIT_MAX}) requis"
        exit $STATE_UNKNOWN
    fi
fi

# Jitter aléatoire 0-3s pour éviter la surcharge du bridge Hue
# lors des checks simultanés (le bridge Hue v2 ne supporte pas la concurrence)
LOCK_FILE="/tmp/hue_bridge_${BRIDGE_IP//./_}.lock"
sleep $(( RANDOM % 3 ))

# Verrou partagé par toutes les sondes Hue, attente de 40 s au plus (timeout
# moteur 60 s), rendu dès l'appel au bridge terminé
compteur=0
while ! mkdir "${LOCK_FILE}" 2>/dev/null; do
    sleep 1
    (( compteur++ ))
    if [[ ${compteur} -ge 40 ]]; then
        echo "UNKNOWN - Bridge Hue occupé (verrou non obtenu après 40 s)"
        exit $STATE_UNKNOWN
    fi
done

API_URL="http://${BRIDGE_IP}/api/${API_TOKEN}/sensors"
RESPONSE=$(curl -s --max-time 10 --config <(option_curl url "$API_URL") 2>/dev/null)
CURL_EXIT=$?
# Appel au bridge terminé : le verrou est rendu avant le traitement local
rmdir "${LOCK_FILE}" 2>/dev/null
LOCK_FILE=""

if [[ $CURL_EXIT -ne 0 ]]; then
    echo "UNKNOWN - Impossible de joindre le bridge Hue - code curl: $CURL_EXIT"
    exit $STATE_UNKNOWN
fi

if ! echo "$RESPONSE" | jq -e . &>/dev/null; then
    echo "UNKNOWN - Réponse invalide du bridge Hue (JSON malformé)"
    exit $STATE_UNKNOWN
fi

if echo "$RESPONSE" | jq -e '.[0].error' &>/dev/null; then
    ERROR_MSG=$(echo "$RESPONSE" | jq -r '.[0].error.description')
    echo "UNKNOWN - Erreur API Hue : $ERROR_MSG"
    exit $STATE_UNKNOWN
fi

# Dictionnaire MAC -> nom de pièce (via capteurs ZLLPresence)
TMP_MAC_MAP=$(mktemp /tmp/hue_mac_map.XXXXXX)
echo "$RESPONSE" | jq -r '
    to_entries[]
    | select(.value.type == "ZLLPresence")
    | select(.value.uniqueid != null)
    | "\(.value.uniqueid | split("-")[0] | ascii_downcase)\t\(.value.name)"
' > "$TMP_MAC_MAP"

# Extraction des capteurs de température
TEMP_SENSORS=$(echo "$RESPONSE" | jq -r '
    to_entries[]
    | select(.value.type == "ZLLTemperature")
    | {
        id: .key,
        hue_name: .value.name,
        mac: (if .value.uniqueid != null then (.value.uniqueid | split("-")[0] | ascii_downcase) else "" end),
        temp_raw: .value.state.temperature,
        reachable: .value.config.reachable,
        lastupdated: .value.state.lastupdated,
        battery: (.value.config.battery // "N/A")
      }
    | @base64
')

if [[ -z "$TEMP_SENSORS" ]]; then
    echo "UNKNOWN - Aucun capteur de température (ZLLTemperature) trouvé sur le bridge"
    exit $STATE_UNKNOWN
fi

# Mode liste
if $LIST_MODE; then
    echo "=== Capteurs de température Hue ==="
    printf "%-6s %-35s %-35s %s\n" "ID" "Nom Hue (brut)" "Nom pièce (résolu)" "Temp"
    printf "%-6s %-35s %-35s %s\n" "------" "-----------------------------------" "-----------------------------------" "------"
    while IFS= read -r encoded; do
        SENSOR=$(echo "$encoded" | base64 --decode)
        ID=$(echo "$SENSOR"       | jq -r '.id')
        HUE_NAME=$(echo "$SENSOR" | jq -r '.hue_name')
        MAC=$(echo "$SENSOR"      | jq -r '.mac')
        TEMP_RAW=$(echo "$SENSOR" | jq -r '.temp_raw')
        TEMP_C=$(LC_ALL=C awk -v t="$TEMP_RAW" 'BEGIN { if (t ~ /^-?[0-9]+$/) printf "%.1f", t / 100; else print "N/A" }')
        ROOM_NAME=$(grep -i "^${MAC}" "$TMP_MAC_MAP" | cut -f2 | head -1)
        [[ -z "$ROOM_NAME" ]] && ROOM_NAME="(non résolu)"
        printf "%-6s %-35s %-35s %s°C\n" "$ID" "$HUE_NAME" "$ROOM_NAME" "$TEMP_C"
    done <<< "$TEMP_SENSORS"
    exit $STATE_OK
fi

# ── Traitement de chaque capteur ──────────────────────────────────────────────
GLOBAL_STATE=$STATE_OK
OUTPUT_LINES=""
PERF_DATA=""

while IFS= read -r encoded; do
    SENSOR=$(echo "$encoded" | base64 --decode)

    ID=$(echo "$SENSOR"       | jq -r '.id')
    HUE_NAME=$(echo "$SENSOR" | jq -r '.hue_name')
    MAC=$(echo "$SENSOR"      | jq -r '.mac')
    TEMP_RAW=$(echo "$SENSOR" | jq -r '.temp_raw')
    REACHABLE=$(echo "$SENSOR"| jq -r '.reachable')
    LAST_UP=$(echo "$SENSOR"  | jq -r '.lastupdated')
    BATTERY=$(echo "$SENSOR"  | jq -r '.battery')

    # Filtre par ID
    if [[ -n "$SENSOR_ID" && "$ID" != "$SENSOR_ID" ]]; then
        continue
    fi

    # Résolution du nom de pièce
    ROOM_NAME=$(grep -i "^${MAC}" "$TMP_MAC_MAP" | cut -f2 | head -1)
    [[ -z "$ROOM_NAME" ]] && ROOM_NAME="$HUE_NAME"

    # Capteur hors ligne
    if [[ "$REACHABLE" == "false" || "$TEMP_RAW" == "null" ]]; then
        OUTPUT_LINES="${OUTPUT_LINES}\n  [INJOIGNABLE] ${ROOM_NAME} - hors ligne (dernier relevé: ${LAST_UP})"
        [[ $GLOBAL_STATE -lt $STATE_WARNING ]] && GLOBAL_STATE=$STATE_WARNING
        continue
    fi

    TEMP_C=$(LC_ALL=C awk -v t="$TEMP_RAW" 'BEGIN { printf "%.1f", t / 100 }')

    # Batterie faible
    BAT_INFO=""
    if [[ "$BATTERY" != "N/A" && "$BATTERY" -le 20 ]]; then
        BAT_INFO=" [BATTERIE FAIBLE: ${BATTERY}%]"
        [[ $GLOBAL_STATE -lt $STATE_WARNING ]] && GLOBAL_STATE=$STATE_WARNING
    fi

    # Évaluation de la plage
    if [[ -n "$CRIT_MIN" && -n "$WARN_MIN" && -n "$WARN_MAX" && -n "$CRIT_MAX" ]]; then
        # Le bridge exprime les températures en centièmes de degré
        STATUS=$(LC_ALL=C awk -v t="$TEMP_RAW" -v cb="$CRIT_MIN" -v wb="$WARN_MIN" -v wh="$WARN_MAX" -v ch="$CRIT_MAX" 'BEGIN {
            if (t >= wb * 100 && t <= wh * 100) print "OK"
            else if (t >= cb * 100 && t <= ch * 100) print "WARNING"
            else print "CRITICAL" }')

        if [[ "$STATUS" == "OK" ]]; then
            :
        elif [[ "$STATUS" == "WARNING" ]]; then
            [[ $GLOBAL_STATE -lt $STATE_WARNING ]] && GLOBAL_STATE=$STATE_WARNING
        else
            STATUS="CRITICAL"
            [[ $GLOBAL_STATE -lt $STATE_CRITICAL ]] && GLOBAL_STATE=$STATE_CRITICAL
        fi

        LABEL="plage OK: ${WARN_MIN}°C-${WARN_MAX}°C / W: ${CRIT_MIN}°C-${WARN_MIN}°C ou ${WARN_MAX}°C-${CRIT_MAX}°C"
    else
        STATUS="OK"
        LABEL="aucun seuil défini"
    fi

    OUTPUT_LINES="${OUTPUT_LINES}\n  [${STATUS}] ${ROOM_NAME} = ${TEMP_C}°C (${LABEL})${BAT_INFO}"

    PERF_NAME=$(echo "$ROOM_NAME" | tr ' ' '_' | tr -cd '[:alnum:]_-')
    # Seuils en plages Nagios (OK dans warn_min:warn_max), seulement si les
    # quatre bornes sont fournies, comme l'évaluation ci-dessus
    SEUILS_PERF=";"
    if [[ -n "$CRIT_MIN" && -n "$WARN_MIN" && -n "$WARN_MAX" && -n "$CRIT_MAX" ]]; then
        SEUILS_PERF="${WARN_MIN}:${WARN_MAX};${CRIT_MIN}:${CRIT_MAX}"
    fi
    PERF_DATA="${PERF_DATA} '${PERF_NAME}'=${TEMP_C};${SEUILS_PERF};;"

done <<< "$TEMP_SENSORS"

if [[ -n "$SENSOR_ID" && -z "$OUTPUT_LINES" ]]; then
    echo "UNKNOWN - ID \"${SENSOR_ID}\" introuvable. Utilisez -l pour lister les IDs disponibles."
    exit $STATE_UNKNOWN
fi

case $GLOBAL_STATE in
    "$STATE_OK")       PREFIX="OK" ;;
    "$STATE_WARNING")  PREFIX="WARNING" ;;
    "$STATE_CRITICAL") PREFIX="CRITICAL" ;;
    *)               PREFIX="UNKNOWN" ;;
esac

OUTPUT_CLEAN=$(echo -e "$OUTPUT_LINES" | sed '/^[[:space:]]*$/d')
FIRST_LINE=$(echo "$OUTPUT_CLEAN" | head -1)
REST_LINES=$(echo "$OUTPUT_CLEAN" | tail -n +2)

if [[ -n "$REST_LINES" ]]; then
    echo -e "${PREFIX} -${FIRST_LINE}\n${REST_LINES} |${PERF_DATA}"
else
    echo -e "${PREFIX} -${FIRST_LINE} |${PERF_DATA}"
fi

exit $GLOBAL_STATE
