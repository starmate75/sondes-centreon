#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_hue_batterie_globale.sh
# Description : Surveille le niveau de batterie des capteurs Philips Hue
# Date        : 2026-12-23
# Version     : 1.5
# MODIF       : 2026-07-13 - Ajout du nombre de batteries concernées dans la sortie
# Usage       : ./check_hue_batterie_globale.sh -H <bridge_ip> [-T <token>] [-w <warning>] [-c <critical>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (warn=20, crit=10) :
#   ./check_hue_batterie_globale.sh -H 10.172.120.225
#
#   Seuils plus stricts :
#   ./check_hue_batterie_globale.sh -H 10.172.120.225 -w 30 -c 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_hue_batterie_globale.sh -H $HOSTADDRESS$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_hue_batterie_globale]=/usr/lib/nagios/plugins/check_hue_batterie_globale.sh -H $ARG1$ -T $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_hue_batterie_globale -a $HOSTADDRESS$ $_HOSTTOKEN$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_hue_batterie_globale : /usr/lib/nagios/plugins/check_hue_batterie_globale.sh -H $ARG1$ -T $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   check_hue_batterie_globale!$HOSTADDRESS$!$_HOSTTOKEN$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

# Valeurs par défaut
HOST=""
TOKEN=""
WARN_THRESHOLD=20
CRIT_THRESHOLD=10
TIMEOUT=10

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

usage() {
    echo "Usage: $(basename "$0") -H <bridge_ip> [-T <token>] [-w <warning>] [-c <critical>] [-t <timeout>]"
    echo "  -H  Adresse IP du bridge Hue (obligatoire)"
    echo "  -T  Token API Hue (défaut : TOKEN_HUE de /etc/centreon/hue_credentials.conf)"
    echo "  -w  Seuil WARNING batterie en % (défaut: ${WARN_THRESHOLD})"
    echo "  -c  Seuil CRITICAL batterie en % (défaut: ${CRIT_THRESHOLD})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Aide"
    exit $STATE_UNKNOWN
}

# ── Nettoyage des fichiers temporaires à la sortie ────────────────────────────
TMP_MAC_MAP=""
TMP_SEEN_MAC=""
nettoyage() {
    [[ -n "${TMP_MAC_MAP:-}"   && -f "$TMP_MAC_MAP" ]]   && rm -f "$TMP_MAC_MAP"
    [[ -n "${TMP_SEEN_MAC:-}"  && -f "$TMP_SEEN_MAC" ]]  && rm -f "$TMP_SEEN_MAC"
}
trap nettoyage EXIT

while getopts "H:T:w:c:t:h" opt; do
    case $opt in
        H) HOST="$OPTARG" ;;
        T) TOKEN="$OPTARG" ;;
        w) WARN_THRESHOLD="$OPTARG" ;;
        c) CRIT_THRESHOLD="$OPTARG" ;;
        t) TIMEOUT="$OPTARG" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit $STATE_UNKNOWN ;;
    esac
done

# Sans -T, la clé vient du fichier : elle n'apparaît pas dans la liste des processus
if [[ -z "${TOKEN:-}" && -r /etc/centreon/hue_credentials.conf ]]; then
    # shellcheck source=/dev/null
    source /etc/centreon/hue_credentials.conf
    TOKEN="${TOKEN_HUE:-}"
fi
if [[ -z "${HOST}" || -z "${TOKEN}" ]]; then
    echo "UNKNOWN - Adresse du bridge (-H) ou clé Hue manquante (-T, ou TOKEN_HUE dans /etc/centreon/hue_credentials.conf)"
    usage
fi

command -v jq &>/dev/null || { echo "UNKNOWN - jq n'est pas installé sur ce système"; exit $STATE_UNKNOWN; }

RESPONSE=$(curl -s --max-time "${TIMEOUT}" --config <(option_curl url "http://${HOST}/api/${TOKEN}/sensors") 2>/dev/null)
CURL_EXIT=$?
if [[ $CURL_EXIT -ne 0 ]]; then
    echo "UNKNOWN - Impossible de joindre le bridge Hue - code curl: $CURL_EXIT"
    exit $STATE_UNKNOWN
fi

# « jq -e . » et non « jq empty », qui accepte une réponse vide
if ! echo "$RESPONSE" | jq -e . &>/dev/null; then
    echo "UNKNOWN - Réponse invalide du bridge Hue"
    exit $STATE_UNKNOWN
fi

if echo "$RESPONSE" | jq -e '.[0].error' &>/dev/null; then
    echo "UNKNOWN - Erreur API Hue : $(echo "$RESPONSE" | jq -r '.[0].error.description')"
    exit $STATE_UNKNOWN
fi

# Dictionnaire MAC -> nom de pièce via ZLLPresence
TMP_MAC_MAP=$(mktemp /tmp/hue_mac_map.XXXXXX)
echo "$RESPONSE" | jq -r '
    to_entries[]
    | select(.value.type == "ZLLPresence")
    | select(.value.uniqueid != null)
    | "\(.value.uniqueid | split("-")[0] | ascii_downcase)\t\(.value.name)"
' > "$TMP_MAC_MAP"

# Dédoublonnage : un capteur par MAC (ZLLPresence en priorité)
TMP_SEEN_MAC=$(mktemp /tmp/hue_seen_mac.XXXXXX)

ko_crit=()
ko_warn=()
total=0

while read -r encoded; do
    SENSOR=$(echo "$encoded" | base64 --decode)
    NAME=$(echo "$SENSOR"    | jq -r '.name')
    BATTERY=$(echo "$SENSOR" | jq -r '.battery')
    MAC=$(echo "$SENSOR"     | jq -r '.mac')

    # Dédoublonnage par MAC
    if [[ -n "$MAC" ]]; then
        if grep -qx "$MAC" "$TMP_SEEN_MAC"; then
            continue
        fi
        echo "$MAC" >> "$TMP_SEEN_MAC"
    fi

    # Résolution du nom de pièce via MAC
    ROOM_NAME=$(grep -i "^${MAC}" "$TMP_MAC_MAP" | cut -f2 | head -1)
    [[ -z "$ROOM_NAME" ]] && ROOM_NAME="$NAME"

    total=$(( total + 1 ))

    BATTERY=${BATTERY%.*}
    if (( BATTERY <= CRIT_THRESHOLD )); then
        ko_crit+=("${ROOM_NAME} (${BATTERY}%)")
    elif (( BATTERY <= WARN_THRESHOLD )); then
        ko_warn+=("${ROOM_NAME} (${BATTERY}%)")
    fi

done < <(echo "$RESPONSE" | jq -r '
    to_entries[]
    | select(.value.config.battery != null)
    | {
        name: .value.name,
        type: .value.type,
        battery: .value.config.battery,
        mac: (if .value.uniqueid != null then (.value.uniqueid | split("-")[0] | ascii_downcase) else "" end)
      }
    | @base64
')

if [[ $total -eq 0 ]]; then
    echo "UNKNOWN - Aucun équipement sur batterie rendu par le bridge Hue"
    exit $STATE_UNKNOWN
fi

if [[ ${#ko_crit[@]} -eq 0 && ${#ko_warn[@]} -eq 0 ]]; then
    echo "OK - ${total} équipements, toutes les batteries OK (seuils: W<=${WARN_THRESHOLD}% / C<=${CRIT_THRESHOLD}%) | 'statut'=0;1;2;0;2"
    exit $STATE_OK
elif [[ ${#ko_crit[@]} -gt 0 ]]; then
    nb_crit=${#ko_crit[@]}
    MSG="${nb_crit} Batterie$([[ $nb_crit -gt 1 ]] && echo s) faible$([[ $nb_crit -gt 1 ]] && echo s) : $(printf '%s, ' "${ko_crit[@]}" | sed 's/, $//')"
    [[ ${#ko_warn[@]} -gt 0 ]] && MSG="${MSG} / WARNING (${#ko_warn[@]}) : $(printf '%s, ' "${ko_warn[@]}" | sed 's/, $//')"
    echo "CRITICAL - ${MSG} | 'statut'=2;1;2;0;2"
    exit $STATE_CRITICAL
else
    nb_warn=${#ko_warn[@]}
    echo "WARNING - ${nb_warn} Batterie$([[ $nb_warn -gt 1 ]] && echo s) faible$([[ $nb_warn -gt 1 ]] && echo s) : $(printf '%s, ' "${ko_warn[@]}" | sed 's/, $//') | 'statut'=1;1;2;0;2"
    exit $STATE_WARNING
fi
