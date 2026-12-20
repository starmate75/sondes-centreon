#!/usr/bin/env bash
# =============================================================================
# NOM         : check_disque_smart.sh
# DESCRIPTION : Vérifie la santé SMART d'un disque (santé globale, secteurs
#               réaffectés, secteurs en attente, température)
# USAGE       : check_disque_smart.sh -d <device> [-w <warn_temp>] [-c <crit_temp>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-05-19
# =============================================================================
# CONFIGURATION SUDO (requis pour l'utilisateur nagios/centreon-monitoring-agent) :
#
#   Ajouter dans /etc/sudoers.d/monitoring-plugins-custom :
#   %monitoring ALL=(root) NOPASSWD: /usr/sbin/smartctl
#
#   La sonde détecte automatiquement si sudo est nécessaire.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification SMART de /dev/sda :
#   ./check_disque_smart.sh -d /dev/sda
#
#   Avec seuils de température personnalisés :
#   ./check_disque_smart.sh -d /dev/sdb -w 40 -c 50
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_disque_smart.sh -d $_SERVICEDEVICE$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Prérequis : sudo configuré via /etc/sudoers.d/monitoring-plugins-custom
#   (voir bloc CONFIGURATION SUDO dans ce script)
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_disque_smart]=/usr/lib/nagios/plugins/check_disque_smart.sh -d $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_disque_smart -a $_SERVICEDEVICE$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Prérequis : sudo configuré via /etc/sudoers.d/monitoring-plugins-custom
#   (voir bloc CONFIGURATION SUDO dans ce script)
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_disque_smart : /usr/lib/nagios/plugins/check_disque_smart.sh -d $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_disque_smart!$_SERVICEDEVICE$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================

# --- Codes retour Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
WARN=45
CRIT=55
TIMEOUT=30
DEVICE=""

# --- Affichage de l'aide ---
usage() {
    echo "Usage: $(basename "$0") -d <device> [-w <warn_temp>] [-c <crit_temp>] [-t <timeout>]"
    echo "  -d  Device à vérifier (ex: /dev/sda) - obligatoire"
    echo "  -w  Seuil warning température en °C  (défaut: ${WARN})"
    echo "  -c  Seuil critical température en °C (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes              (défaut: ${TIMEOUT})"
    exit "${UNKNOWN}"
}

# --- Parsing des options ---
while getopts "d:w:c:t:h" opt; do
    case "${opt}" in
        d) DEVICE="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

# --- Vérification de l'option device ---
if [[ -z "${DEVICE}" ]]; then
    echo "UNKNOWN - Option -d (device) obligatoire"
    exit "${UNKNOWN}"
fi

# --- Vérification de la disponibilité de smartctl ---
if ! command -v smartctl &>/dev/null; then
    echo "UNKNOWN - smartctl non installé (paquet smartmontools requis)"
    exit "${UNKNOWN}"
fi

# --- Vérification de l'existence du device ---
if [[ ! -b "${DEVICE}" ]]; then
    echo "UNKNOWN - Device '${DEVICE}' inexistant ou non accessible"
    exit "${UNKNOWN}"
fi

# --- Déterminer si sudo est nécessaire pour smartctl ---
SMARTCTL_CMD="smartctl"
if ! smartctl -H "${DEVICE}" &>/dev/null 2>&1; then
    if sudo -n smartctl -H "${DEVICE}" &>/dev/null 2>&1; then
        SMARTCTL_CMD="sudo smartctl"
    fi
fi

# --- Vérification de la santé globale ---
health_output=$(timeout "${TIMEOUT}" ${SMARTCTL_CMD} -H "${DEVICE}" 2>&1)
smart_rc=$?

if echo "${health_output}" | grep -qi "permission denied\|operation not permitted"; then
    echo "UNKNOWN - Droits insuffisants pour accéder à ${DEVICE}"
    echo "UNKNOWN - Configurer sudo : voir bloc CONFIGURATION SUDO dans ce script"
    exit "${UNKNOWN}"
fi

if [[ "${smart_rc}" -eq 127 ]]; then
    echo "UNKNOWN - Commande smartctl introuvable"
    exit "${UNKNOWN}"
fi

# Extraction du résultat de santé (PASSED ou FAILED)
health_status=$(echo "${health_output}" | grep -i "overall-health\|SMART overall-health" | awk -F': ' '{print $NF}' | tr -d ' \r')
if [[ -z "${health_status}" ]]; then
    health_status="UNKNOWN"
fi

# --- Récupération des attributs SMART ---
attribs_output=$(timeout "${TIMEOUT}" ${SMARTCTL_CMD} -A "${DEVICE}" 2>&1)

# Extraction des valeurs clés
# Reallocated_Sector_Ct (ID 5)
reallocated=$(echo "${attribs_output}" | awk '/Reallocated_Sector_Ct/ {print $10}')
# Current_Pending_Sector (ID 197)
pending=$(echo "${attribs_output}" | awk '/Current_Pending_Sector/ {print $10}')
# Temperature_Celsius (ID 194) - valeur brute (dernière colonne)
temperature=$(echo "${attribs_output}" | awk '/Temperature_Celsius/ {print $10}')

# Valeurs par défaut si non trouvées
reallocated="${reallocated:-0}"
pending="${pending:-0}"
temperature="${temperature:-0}"

# Nettoyage des valeurs (supprimer espaces éventuels)
reallocated=$(echo "${reallocated}" | tr -d ' ')
pending=$(echo "${pending}" | tr -d ' ')
temperature=$(echo "${temperature}" | tr -d ' ')

# Vérification que les valeurs sont numériques
if ! [[ "${reallocated}" =~ ^[0-9]+$ ]]; then reallocated=0; fi
if ! [[ "${pending}" =~ ^[0-9]+$ ]]; then pending=0; fi
if ! [[ "${temperature}" =~ ^[0-9]+$ ]]; then temperature=0; fi

# --- Perfdata ---
perfdata="'temperature'=${temperature};${WARN};${CRIT} 'reallocated'=${reallocated} 'pending'=${pending}"

# --- Évaluation du statut ---
statut="${OK}"
messages=""

# Santé globale FAILED = CRITICAL immédiat
if echo "${health_status}" | grep -qi "FAILED"; then
    messages="${messages} SMART health: FAILED!"
    statut="${CRITICAL}"
fi

# Secteurs réaffectés
if [[ "${reallocated}" -gt 0 ]]; then
    messages="${messages} Secteurs réaffectés: ${reallocated}!"
    statut="${CRITICAL}"
fi

# Secteurs en attente de remappage
if [[ "${pending}" -gt 0 ]]; then
    messages="${messages} Secteurs en attente: ${pending}!"
    statut="${CRITICAL}"
fi

# Température
if [[ "${temperature}" -ge "${CRIT}" ]]; then
    messages="${messages} Température: ${temperature}°C!"
    [[ "${statut}" -lt "${CRITICAL}" ]] && statut="${CRITICAL}"
elif [[ "${temperature}" -ge "${WARN}" ]]; then
    messages="${messages} Température: ${temperature}°C"
    [[ "${statut}" -lt "${WARNING}" ]] && statut="${WARNING}"
fi

info_base="${DEVICE}: health=${health_status}, temp=${temperature}°C, réaffectés=${reallocated}, en attente=${pending}"

case "${statut}" in
    "${CRITICAL}")
        echo "CRITICAL - ${info_base}${messages} | ${perfdata}"
        exit "${CRITICAL}"
        ;;
    "${WARNING}")
        echo "WARNING - ${info_base}${messages} | ${perfdata}"
        exit "${WARNING}"
        ;;
    *)
        echo "OK - ${info_base} | ${perfdata}"
        exit "${OK}"
        ;;
esac
