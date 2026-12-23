#!/usr/bin/env bash
# =============================================================================
# NOM         : check_hue_contact.sh
# DESCRIPTION : Surveille les capteurs d'ouverture/fermeture Hue Secure Contact
#               via l'API v2 du bridge Hue. Vérifie l'état ouvert/fermé et
#               la batterie de chaque capteur, et l'ouverture du boîtier
#               (ressource tamper : trappe à pile ouverte ou sabotage) → WARNING.
# USAGE       : check_hue_contact.sh -H <bridge_ip> [-T <token>] [-i <id>] [-w <warn_bat>] [-c <crit_bat>] [-l] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.4
# DATE        : 2026-12-23
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Lister tous les capteurs contact disponibles :
#   ./check_hue_contact.sh -H 10.172.120.225 -l
#
#   Surveiller tous les capteurs (alerte si l'un est ouvert) :
#   ./check_hue_contact.sh -H 10.172.120.225
#
#   Surveiller un capteur spécifique par son ID :
#   ./check_hue_contact.sh -H 10.172.120.225 -i 3f2a9c1e-0000-4000-8000-000000000001
#
#   Avec seuils batterie personnalisés :
#   ./check_hue_contact.sh -H 10.172.120.225 -w 30 -c 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_hue_contact.sh -H $HOSTADDRESS$
#   $USER1$/check_hue_contact.sh -H $HOSTADDRESS$ -i $_SERVICEID$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_hue_contact]=/usr/lib/nagios/plugins/check_hue_contact.sh -H $ARG1$ -T $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_hue_contact -a $HOSTADDRESS$ $_HOSTTOKEN$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_hue_contact : /usr/lib/nagios/plugins/check_hue_contact.sh -H $ARG1$ -T $ARG2$
#   Commande Centreon :
#   check_hue_contact!$HOSTADDRESS$!$_HOSTTOKEN$
#
# =============================================================================

# --- Codes retour Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
HOST=""
TOKEN=""
SENSOR_ID=""
WARN_BAT=20
CRIT_BAT=10
TIMEOUT=10
LIST_MODE=0

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

# --- Aide ---
usage() {
    echo "Usage: $(basename "$0") -H <bridge_ip> [-T <token>] [-i <sensor_id>] [-w <warn_bat>] [-c <crit_bat>] [-l] [-t <timeout>]"
    echo "  -H  Adresse IP du bridge Hue (obligatoire)"
    echo "  -T  Token API Hue (défaut : TOKEN_HUE de /etc/centreon/hue_credentials.conf)"
    echo "  -i  ID du capteur à surveiller (défaut: tous)"
    echo "  -w  Seuil WARNING batterie en % (défaut: ${WARN_BAT})"
    echo "  -c  Seuil CRITICAL batterie en % (défaut: ${CRIT_BAT})"
    echo "  -l  Lister les capteurs disponibles"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Aide"
    exit "${UNKNOWN}"
}

# --- Parsing des options ---
while getopts "H:T:i:w:c:lt:h" opt; do
    case "${opt}" in
        H) HOST="${OPTARG}" ;;
        T) TOKEN="${OPTARG}" ;;
        i) SENSOR_ID="${OPTARG}" ;;
        w) WARN_BAT="${OPTARG}" ;;
        c) CRIT_BAT="${OPTARG}" ;;
        l) LIST_MODE=1 ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

# --- Vérifications ---
# Sans -T, la clé vient du fichier : elle n'apparaît pas dans la liste des processus
if [[ -z "${TOKEN:-}" && -r /etc/centreon/hue_credentials.conf ]]; then
    # shellcheck source=/dev/null
    source /etc/centreon/hue_credentials.conf
    TOKEN="${TOKEN_HUE:-}"
fi
if [[ -z "${HOST}" || -z "${TOKEN}" ]]; then
    echo "UNKNOWN - Adresse du bridge (-H) ou clé Hue manquante (-T, ou TOKEN_HUE dans /etc/centreon/hue_credentials.conf)"
    exit "${UNKNOWN}"
fi

if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - jq requis (sudo apt install jq)"
    exit "${UNKNOWN}"
fi

# --- Verrou partagé par toutes les sondes Hue (bridge peu tolérant à la
# concurrence) : jitter aléatoire puis attente de 40 s au plus (timeout
# moteur 60 s), verrou rendu dès le dernier appel ---
readonly LOCK_DIR="/tmp/hue_bridge_${HOST//./_}.lock"
sleep $(( RANDOM % 3 ))
compteur_lock=0
while ! mkdir "${LOCK_DIR}" 2>/dev/null; do
    sleep 1
    (( compteur_lock++ ))
    if [[ ${compteur_lock} -ge 40 ]]; then
        echo "UNKNOWN - Bridge Hue occupé (verrou non obtenu après 40 s)"
        exit "${UNKNOWN}"
    fi
done
trap 'rmdir "${LOCK_DIR}" 2>/dev/null' EXIT

# --- Récupération des données API v2 ---
BASE_URL="https://${HOST}/clip/v2/resource"
CURL_OPTS=(-sk --max-time "${TIMEOUT}")

# Capteurs contact
json_contact=$(curl "${CURL_OPTS[@]}" --config <(option_curl header "hue-application-key: ${TOKEN}") "${BASE_URL}/contact" 2>/dev/null)
if ! jq -e '(.errors | length == 0) and (.data | length > 0)' <<< "${json_contact}" &>/dev/null; then
    echo "UNKNOWN - Bridge Hue ${HOST} : injoignable, clé refusée ou aucun capteur de contact"
    exit "${UNKNOWN}"
fi

# Devices (pour les noms)
json_devices=$(curl "${CURL_OPTS[@]}" --config <(option_curl header "hue-application-key: ${TOKEN}") "${BASE_URL}/device" 2>/dev/null)

# Alimentation (pour les batteries)
json_power=$(curl "${CURL_OPTS[@]}" --config <(option_curl header "hue-application-key: ${TOKEN}") "${BASE_URL}/device_power" 2>/dev/null)

# Ouverture du boîtier (tamper)
json_tamper=$(curl "${CURL_OPTS[@]}" --config <(option_curl header "hue-application-key: ${TOKEN}") "${BASE_URL}/tamper" 2>/dev/null)

# Appels au bridge terminés : le verrou est rendu avant le traitement local
rmdir "${LOCK_DIR}" 2>/dev/null
trap - EXIT

# --- Mode liste ---
if [[ "${LIST_MODE}" -eq 1 ]]; then
    echo "=== Capteurs contact Hue ==="
    printf "%-38s %-35s %-10s %-8s\n" "ID" "Nom" "État" "Batterie"
    printf "%-38s %-35s %-10s %-8s\n" "--------------------------------------" \
        "-----------------------------------" "----------" "--------"

    while IFS='|' read -r contact_id owner_rid state; do
        # Résoudre le nom via device
        nom=$(echo "${json_devices}" | jq -r \
            --arg rid "${owner_rid}" \
            '.data[] | select(.id == $rid) | .metadata.name // "Inconnu"' 2>/dev/null)

        # Résoudre la batterie
        batterie=$(echo "${json_power}" | jq -r \
            --arg rid "${owner_rid}" \
            '.data[] | select(.owner.rid == $rid) | .power_state.battery_level // "?"' 2>/dev/null)

        etat_fr="fermé"
        [[ "${state}" == "no_contact" ]] && etat_fr="OUVERT"

        printf "%-38s %-35s %-10s %s%%\n" "${contact_id}" "${nom}" "${etat_fr}" "${batterie}"
    done < <(echo "${json_contact}" | jq -r \
        '.data[] | [.id, .owner.rid, .contact_report.state] | join("|")' 2>/dev/null)

    exit "${OK}"
fi

# --- Mode supervision ---
# Filtrer par ID si spécifié
if [[ -n "${SENSOR_ID}" ]]; then
    sensors_json=$(echo "${json_contact}" | jq -r \
        --arg id "${SENSOR_ID}" \
        '[.data[] | select(.id == $id)]' 2>/dev/null)
    nb=$(echo "${sensors_json}" | jq 'length' 2>/dev/null)
    if [[ "${nb}" -eq 0 ]]; then
        echo "UNKNOWN - Capteur '${SENSOR_ID}' introuvable"
        exit "${UNKNOWN}"
    fi
else
    sensors_json=$(echo "${json_contact}" | jq '.data' 2>/dev/null)
fi

# --- Évaluation ---
statut="${OK}"
msgs_critical=()
msgs_warning=()
msgs_ok=()
perfdata=""
nb_total=0
nb_ouverts=0

while IFS='|' read -r contact_id owner_rid state; do
    (( nb_total++ ))

    # Nom du capteur
    nom=$(echo "${json_devices}" | jq -r \
        --arg rid "${owner_rid}" \
        '.data[] | select(.id == $rid) | .metadata.name // "Capteur inconnu"' 2>/dev/null)
    nom="${nom:-Capteur inconnu}"

    # Batterie
    batterie=$(echo "${json_power}" | jq -r \
        --arg rid "${owner_rid}" \
        '.data[] | select(.owner.rid == $rid) | .power_state.battery_level // -1' 2>/dev/null)
    batterie="${batterie:--1}"

    bat_state=$(echo "${json_power}" | jq -r \
        --arg rid "${owner_rid}" \
        '.data[] | select(.owner.rid == $rid) | .power_state.battery_state // "unknown"' 2>/dev/null)

    # Boîtier ouvert : au moins un rapport tamper à l'état tampered
    sources_tamper=$(echo "${json_tamper}" | jq -r \
        --arg rid "${owner_rid}" \
        '[ .data[]? | select(.owner.rid == $rid) | .tamper_reports[]? | select(.state == "tampered") | (if .source == "battery_door" then "trappe à pile" else .source end) ] | unique | join(", ")' 2>/dev/null)
    if [[ -n "${sources_tamper}" ]]; then
        msgs_warning+=("${nom}: boîtier ouvert (${sources_tamper})")
        [[ "${statut}" -lt "${WARNING}" ]] && statut="${WARNING}"
    fi

    # Label perfdata (nom nettoyé)
    label=$(echo "${nom}" | sed 's/[^a-zA-Z0-9]/_/g' | tr '[:upper:]' '[:lower:]')

    # État contact
    if [[ "${state}" == "no_contact" ]]; then
        (( nb_ouverts++ ))
        msgs_critical+=("${nom}: OUVERT")
        [[ "${statut}" -lt "${CRITICAL}" ]] && statut="${CRITICAL}"
    fi

    # Batterie
    if [[ "${batterie}" -ge 0 ]]; then
        perfdata="${perfdata} 'bat_${label}'=${batterie}%;${WARN_BAT};${CRIT_BAT};0;100"
        if [[ "${batterie}" -le "${CRIT_BAT}" ]]; then
            msgs_critical+=("${nom}: batterie critique ${batterie}%")
            [[ "${statut}" -lt "${CRITICAL}" ]] && statut="${CRITICAL}"
        elif [[ "${batterie}" -le "${WARN_BAT}" ]]; then
            msgs_warning+=("${nom}: batterie faible ${batterie}%")
            [[ "${statut}" -lt "${WARNING}" ]] && statut="${WARNING}"
        else
            [[ "${state}" == "contact" ]] && msgs_ok+=("${nom}: fermé (bat: ${batterie}%)")
        fi
    else
        [[ "${state}" == "contact" ]] && msgs_ok+=("${nom}: fermé")
    fi

done < <(echo "${sensors_json}" | jq -r \
    '.[] | [.id, .owner.rid, .contact_report.state] | join("|")' 2>/dev/null)

# Perfdata globale
perfdata="'ouverts'=${nb_ouverts} 'total'=${nb_total}${perfdata}"

# --- Construction du message ---
case "${statut}" in
    "${CRITICAL}")
        msg=$(printf '%s, ' "${msgs_critical[@]}" | sed 's/, $//')
        [[ ${#msgs_warning[@]} -gt 0 ]] && msg="${msg} / Attention : $(printf '%s, ' "${msgs_warning[@]}" | sed 's/, $//')"
        echo "CRITICAL - ${msg} | ${perfdata}"
        exit "${CRITICAL}"
        ;;
    "${WARNING}")
        msg=$(printf '%s, ' "${msgs_warning[@]}" | sed 's/, $//')
        [[ ${#msgs_ok[@]} -gt 0 ]] && msg="${msg} (${#msgs_ok[@]} capteur(s) OK)"
        echo "WARNING - ${msg} | ${perfdata}"
        exit "${WARNING}"
        ;;
    *)
        echo "OK - ${nb_total} capteur(s) fermé(s), batteries OK | ${perfdata}"
        exit "${OK}"
        ;;
esac
