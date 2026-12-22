#!/usr/bin/env bash
# =============================================================================
# NOM         : check_disque_smart.sh
# DESCRIPTION : Vérifie la santé SMART d'un disque ATA, SAS ou NVMe (santé
#               globale, secteurs réaffectés et en attente, erreurs de média,
#               usure, température)
# USAGE       : check_disque_smart.sh -d <device> [-w <warn_temp>] [-c <crit_temp>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# DATE        : 2026-12-22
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

# --- Lecture SMART ---
# Bits 0 et 1 du code retour : le disque n'a pas pu être ouvert, on repasse par
# sudo. Les autres bits décrivent l'état du disque et n'empêchent pas la lecture :
# les prendre pour un refus ferait perdre justement les disques en panne
smart_output=$(timeout "${TIMEOUT}" smartctl -H -A "${DEVICE}" 2>&1)
smart_rc=$?
if (( smart_rc & 3 )) && [[ "${EUID}" -ne 0 ]]; then
    smart_output=$(timeout "${TIMEOUT}" sudo -n smartctl -H -A "${DEVICE}" 2>&1)
    smart_rc=$?
fi

if [[ "${smart_rc}" -eq 124 ]]; then
    echo "UNKNOWN - ${DEVICE} : smartctl sans réponse en ${TIMEOUT}s"
    exit "${UNKNOWN}"
fi
if grep -qiE "permission denied|operation not permitted|password is required|not allowed|interactive authentication" <<< "${smart_output}"; then
    echo "UNKNOWN - Droits insuffisants pour accéder à ${DEVICE} : voir CONFIGURATION SUDO dans la sonde"
    exit "${UNKNOWN}"
fi

# ATA et NVMe : « overall-health … result: PASSED » ; SAS : « SMART Health Status: OK »
health_status=$(sed -nE 's/^SMART (overall-health.*result|Health Status): *(.*[^ \r]).*$/\2/p' <<< "${smart_output}" | head -1)
if [[ -z "${health_status}" ]]; then
    echo "UNKNOWN - ${DEVICE} : état SMART illisible ($(grep -vE '^(smartctl|Copyright|=|$)' <<< "${smart_output}" | head -1 | tr '|' '/' | cut -c1-120))"
    exit "${UNKNOWN}"
fi

# Valeur brute d'un attribut ATA (10e colonne), vide si le disque ne le publie pas
attribut_ata() {
    awk -v nom="$1" '$2 == nom && $10 ~ /^[0-9]+/ { print $10 + 0; exit }' <<< "${smart_output}"
}

# Nombre d'une ligne « Libellé: 1,234 » (SAS et NVMe)
valeur_libelle() {
    sed -nE "s/^$1: *([0-9][0-9, ]*).*/\\1/p" <<< "${smart_output}" | head -1 | tr -d ', '
}

reallocated=$(attribut_ata Reallocated_Sector_Ct)
[[ -z "${reallocated}" ]] && reallocated=$(valeur_libelle "Elements in grown defect list")
pending=$(attribut_ata Current_Pending_Sector)
erreurs_media=$(valeur_libelle "Media and Data Integrity Errors")
usure=$(valeur_libelle "Percentage Used")
temperature=$(attribut_ata Temperature_Celsius)
[[ -z "${temperature}" ]] && temperature=$(attribut_ata Airflow_Temperature_Cel)
[[ -z "${temperature}" ]] && temperature=$(valeur_libelle "Current Drive Temperature")
[[ -z "${temperature}" ]] && temperature=$(valeur_libelle "Temperature")
[[ "${temperature}" =~ ^[0-9]+$ ]] || temperature=""

# --- Perfdata ---
perfdata="'reallocated'=${reallocated:-0} 'pending'=${pending:-0}"
[[ -n "${temperature}" ]] && perfdata="'temperature'=${temperature};${WARN};${CRIT} ${perfdata}"
[[ -n "${erreurs_media}" ]] && perfdata="${perfdata} 'erreurs_media'=${erreurs_media}"
[[ -n "${usure}" ]] && perfdata="${perfdata} 'usure'=${usure}%;90;;0"

# --- Évaluation du statut ---
statut="${OK}"
messages=""

# Tout autre verdict que PASSED (ATA, NVMe) ou OK (SAS) annonce une panne
if [[ "${health_status}" != "PASSED" && "${health_status}" != "OK" ]]; then
    messages="${messages} SMART health: ${health_status%!}!"
    statut="${CRITICAL}"
fi

# Secteurs réaffectés
if [[ "${reallocated:-0}" -gt 0 ]]; then
    messages="${messages} Secteurs réaffectés: ${reallocated}!"
    statut="${CRITICAL}"
fi

# Erreurs de média NVMe : données perdues ou illisibles
if [[ "${erreurs_media:-0}" -gt 0 ]]; then
    messages="${messages} Erreurs de média: ${erreurs_media}!"
    statut="${CRITICAL}"
fi

# Secteurs en attente de remappage
if [[ "${pending:-0}" -gt 0 ]]; then
    messages="${messages} Secteurs en attente: ${pending}!"
    statut="${CRITICAL}"
fi

# Usure NVMe : 100 % = endurance garantie consommée
if [[ "${usure:-0}" -ge 90 ]]; then
    messages="${messages} Usure: ${usure}%"
    [[ "${statut}" -lt "${WARNING}" ]] && statut="${WARNING}"
fi

# Température
if [[ -n "${temperature}" && "${temperature}" -ge "${CRIT}" ]]; then
    messages="${messages} Température: ${temperature}°C!"
    [[ "${statut}" -lt "${CRITICAL}" ]] && statut="${CRITICAL}"
elif [[ -n "${temperature}" && "${temperature}" -ge "${WARN}" ]]; then
    messages="${messages} Température: ${temperature}°C"
    [[ "${statut}" -lt "${WARNING}" ]] && statut="${WARNING}"
fi

texte_temperature="non publiée"
[[ -n "${temperature}" ]] && texte_temperature="${temperature}°C"
info_base="${DEVICE}: health=${health_status}, temp=${texte_temperature}, réaffectés=${reallocated:-0}, en attente=${pending:-0}"
[[ -n "${erreurs_media}" ]] && info_base="${info_base}, erreurs de média=${erreurs_media}"
[[ -n "${usure}" ]] && info_base="${info_base}, usure=${usure}%"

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
