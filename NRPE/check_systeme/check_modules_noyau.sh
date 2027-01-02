#!/usr/bin/env bash
# =============================================================================
# NOM         : check_modules_noyau.sh
# DESCRIPTION : Vérifie les modules kernel chargés par rapport à une liste blanche
# USAGE       : check_modules_noyau.sh [-f <whitelist>] [-i] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# INITIALISATION : Créer la liste blanche au premier lancement
#
#   # Première exécution (crée automatiquement la référence et sort OK) :
#   sudo /usr/lib/nagios/plugins/check_modules_noyau.sh
#
#   # Ou forcer la réinitialisation après chargement intentionnel d'un module :
#   sudo /usr/lib/nagios/plugins/check_modules_noyau.sh -i
#
#   # Fichier de liste blanche par défaut :
#   /var/cache/centreon/modules_autorises.conf
#
# ATTENTION : Relancer avec -i après tout chargement intentionnel de module,
#             sinon la sonde restera en CRITICAL.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Initialiser la liste blanche (premier lancement) :
#   sudo ./check_modules_noyau.sh -i
#
#   Vérification normale :
#   ./check_modules_noyau.sh
#
#   Avec liste blanche personnalisée :
#   ./check_modules_noyau.sh -f /etc/centreon/mes_modules_autorises.conf
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_modules_noyau.sh
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_modules_noyau]=/usr/lib/nagios/plugins/check_modules_noyau.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_modules_noyau
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_modules_noyau : /usr/lib/nagios/plugins/check_modules_noyau.sh
#   Commande Centreon :
#   check_modules_noyau
#
# =============================================================================
# CONFIGURATION SUDO (requis si /var/cache/centreon n'appartient pas à l'utilisateur) :
#
#   Ajouter dans /etc/sudoers.d/monitoring-plugins-custom :
#   %monitoring ALL=(root) NOPASSWD: /bin/mkdir -p /var/cache/centreon
#   %monitoring ALL=(root) NOPASSWD: /bin/chown * /var/cache/centreon
#
#   sudo chmod 440 /etc/sudoers.d/monitoring-plugins-custom
# =============================================================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"
readonly VERSION="1.2"
readonly CACHE_DIR="/var/cache/centreon"
readonly WHITELIST_DEFAULT="${CACHE_DIR}/modules_autorises.conf"

TIMEOUT=10
FICHIER_WHITELIST="${WHITELIST_DEFAULT}"
INIT=false

usage() {
    echo "Usage: ${PROGNAME} [-f <fichier_whitelist>] [-i] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -f  Fichier liste blanche des modules (défaut: ${WHITELIST_DEFAULT})"
    echo "  -i  Initialiser/mettre à jour la liste blanche depuis l'état actuel"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "f:it:h" opt; do
    case "${opt}" in
        f) FICHIER_WHITELIST="${OPTARG}" ;;
        i) INIT=true ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if ! command -v lsmod &>/dev/null; then
    echo "UNKNOWN - Commande 'lsmod' introuvable"
    exit $UNKNOWN
fi

if [[ ! -d "${CACHE_DIR}" ]]; then
    mkdir -p "${CACHE_DIR}" 2>/dev/null || \
    sudo mkdir -p "${CACHE_DIR}" 2>/dev/null || {
        echo "UNKNOWN - Impossible de créer ${CACHE_DIR} (même avec sudo)"
        exit $UNKNOWN
    }
    sudo chown "$(whoami):$(whoami)" "${CACHE_DIR}" 2>/dev/null || true
fi

if [[ ! -w "${CACHE_DIR}" ]]; then
    sudo chown "$(whoami):$(whoami)" "${CACHE_DIR}" 2>/dev/null || {
        echo "UNKNOWN - Répertoire ${CACHE_DIR} non accessible en écriture"
        exit $UNKNOWN
    }
fi

# Liste des modules actuellement chargés
modules_actuels=$(timeout "${TIMEOUT}" lsmod 2>/dev/null | tail -n +2 | awk '{print $1}' | LC_ALL=C sort)
[[ -n "${modules_actuels}" ]] || {
    echo "UNKNOWN - Impossible de lire la liste des modules (lsmod échoué)"
    exit $UNKNOWN
}

nb_modules=$(echo "${modules_actuels}" | wc -l)

# Mode initialisation : créer ou mettre à jour la liste blanche
if [[ "${INIT}" == true ]]; then
    echo "${modules_actuels}" > "${FICHIER_WHITELIST}"
    echo "# Liste blanche modules noyau - initialisée le $(date '+%Y-%m-%d %H:%M:%S')" >> "${FICHIER_WHITELIST}" || true
    echo "OK - Liste blanche initialisée avec ${nb_modules} modules dans ${FICHIER_WHITELIST} | 'modules_ok'=${nb_modules} 'modules_non_autorises'=0"
    exit $OK
fi

# Premier lancement : liste blanche absente → on la crée automatiquement
if [[ ! -f "${FICHIER_WHITELIST}" ]]; then
    echo "${modules_actuels}" > "${FICHIER_WHITELIST}"
    echo "OK - Premier lancement : liste blanche créée avec ${nb_modules} modules (${FICHIER_WHITELIST}) | 'modules_ok'=${nb_modules} 'modules_non_autorises'=0"
    exit $OK
fi

# Chargement de la liste blanche (ignore les commentaires et lignes vides)
modules_autorises=$(grep -v '^#' "${FICHIER_WHITELIST}" | grep -v '^[[:space:]]*$' | LC_ALL=C sort) || modules_autorises=""

if [[ -z "${modules_autorises}" ]]; then
    echo "UNKNOWN - Liste blanche vide : ${FICHIER_WHITELIST} (relancer avec -i)"
    exit $UNKNOWN
fi

# Modules non autorisés = présents maintenant mais pas dans la liste blanche
modules_non_autorises=$(LC_ALL=C comm -23 \
    <(echo "${modules_actuels}") \
    <(echo "${modules_autorises}") 2>/dev/null) || modules_non_autorises=""

nb_non_autorises=$(echo "${modules_non_autorises}" | grep -c '[a-z]' 2>/dev/null) || nb_non_autorises=0
nb_autorises=$(echo "${modules_actuels}" | grep -c '[a-z]' 2>/dev/null) || nb_autorises=0

perfdata="'modules_ok'=${nb_autorises} 'modules_non_autorises'=${nb_non_autorises}"

if (( nb_non_autorises > 0 )); then
    liste=$(echo "${modules_non_autorises}" | tr '\n' ',' | sed 's/,$//')
    echo "CRITICAL - ${nb_non_autorises} module(s) non autorisé(s) détecté(s) : ${liste} | ${perfdata}"
    exit $CRITICAL
fi

echo "OK - ${nb_autorises} modules chargés, tous dans la liste blanche | ${perfdata}"
exit $OK
