#!/usr/bin/env bash
# =============================================================================
# NOM         : check_charge_moyenne.sh
# DESCRIPTION : Vérifie la charge moyenne du système (load average)
# USAGE       : check_charge_moyenne.sh [-w <warn>] [-c <crit>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# Les seuils sont exprimés en ratio load/cœurs
# Exemple : -w 0.8 -c 1.0 = alerter à 80% / 100% des cœurs saturés
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut :
#   ./check_charge_moyenne.sh
#
#   Avec seuils de ratio personnalisés :
#   ./check_charge_moyenne.sh -w 0.7 -c 0.9
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_charge_moyenne.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_charge_moyenne]=/usr/lib/nagios/plugins/check_charge_moyenne.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_charge_moyenne -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_charge_moyenne : /usr/lib/nagios/plugins/check_charge_moyenne.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_charge_moyenne!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# --- Codes retour Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
WARN="0.8"
CRIT="1.0"
TIMEOUT=10

# --- Affichage de l'aide ---
usage() {
    echo "Usage: $(basename "$0") [-w <warn_ratio>] [-c <crit_ratio>] [-t <timeout>]"
    echo "  -w  Seuil warning en ratio load/cœurs  (défaut: ${WARN})"
    echo "  -c  Seuil critical en ratio load/cœurs (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes                 (défaut: ${TIMEOUT})"
    exit "${UNKNOWN}"
}

# --- Parsing des options ---
while getopts "w:c:t:h" opt; do
    case "${opt}" in
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

# --- Lecture de /proc/loadavg ---
if [[ ! -r /proc/loadavg ]]; then
    echo "UNKNOWN - Impossible de lire /proc/loadavg"
    exit "${UNKNOWN}"
fi

load_raw=$(timeout "${TIMEOUT}" cat /proc/loadavg 2>/dev/null)
if [[ $? -ne 0 || -z "${load_raw}" ]]; then
    echo "UNKNOWN - Échec de la lecture de /proc/loadavg"
    exit "${UNKNOWN}"
fi

# Extraction des valeurs load1, load5, load15
load1=$(echo "${load_raw}"  | awk '{print $1}')
load5=$(echo "${load_raw}"  | awk '{print $2}')
load15=$(echo "${load_raw}" | awk '{print $3}')

# --- Comptage des cœurs CPU ---
if [[ ! -r /proc/cpuinfo ]]; then
    echo "UNKNOWN - Impossible de lire /proc/cpuinfo"
    exit "${UNKNOWN}"
fi

nb_coeurs=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null)
if [[ -z "${nb_coeurs}" || "${nb_coeurs}" -eq 0 ]]; then
    echo "UNKNOWN - Impossible de compter les cœurs CPU"
    exit "${UNKNOWN}"
fi

# --- Calcul du ratio load1 / nb_coeurs (comparaison via awk) ---
# awk retourne 1 si la condition est vraie, 0 sinon
ratio_depasse_crit=$(awk -v charge_val="${load1}" -v coeurs="${nb_coeurs}" -v seuil="${CRIT}" \
    'BEGIN { if ((charge_val / coeurs) >= seuil) print 1; else print 0 }')
ratio_depasse_warn=$(awk -v charge_val="${load1}" -v coeurs="${nb_coeurs}" -v seuil="${WARN}" \
    'BEGIN { if ((charge_val / coeurs) >= seuil) print 1; else print 0 }')

# Calcul du ratio pour affichage
ratio_display=$(awk -v charge_val="${load1}" -v coeurs="${nb_coeurs}" \
    'BEGIN { printf "%.2f", charge_val / coeurs }')

# --- Perfdata ---
# Seuils ramenés à l'échelle de la métrique : ratio × nombre de cœurs
seuils_load1=$(LC_ALL=C awk -v w="${WARN}" -v c="${CRIT}" -v n="${nb_coeurs}" 'BEGIN { printf "%g;%g", w * n, c * n }')
perfdata="'load1'=${load1};${seuils_load1};0; 'load5'=${load5};;;0; 'load15'=${load15};;;0; 'coeurs'=${nb_coeurs}"

# --- Évaluation du statut ---
message="Load: ${load1}/${load5}/${load15} sur ${nb_coeurs} cœur(s) (ratio: ${ratio_display})"

if [[ "${ratio_depasse_crit}" -eq 1 ]]; then
    echo "CRITICAL - ${message} | ${perfdata}"
    exit "${CRITICAL}"
elif [[ "${ratio_depasse_warn}" -eq 1 ]]; then
    echo "WARNING - ${message} | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - ${message} | ${perfdata}"
    exit "${OK}"
fi
