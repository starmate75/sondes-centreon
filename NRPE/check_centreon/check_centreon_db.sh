#!/usr/bin/env bash
# =============================================================================
# NOM         : check_centreon_db.sh
# DESCRIPTION : Vérifie la base MariaDB de Centreon (taille, slow queries, purge)
# USAGE       : check_centreon_db.sh [-w <warn_gb>] [-c <crit_gb>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.3
# MODIF       : 1.3 : nom du programme lu sans processus
# =============================================================================
# CONFIGURATION : Créer le fichier de credentials MariaDB avant utilisation
#
#   sudo bash -c 'cat > /etc/centreon/db_credentials.conf << EOF
#   # Credentials MariaDB Centreon - créé le $(date +%Y-%m-%d)
#   DB_HOST="localhost"
#   DB_PORT="3306"
#   DB_USER="centreon"
#   DB_PASSWORD="mot_de_passe"
#   EOF'
#   sudo chmod 640 /etc/centreon/db_credentials.conf
#   sudo chown root:centreon /etc/centreon/db_credentials.conf
#
# VÉRIFICATION : check_centreon_db.sh -w 10 -c 20 -t 15
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (10 GB / 20 GB) :
#   ./check_centreon_db.sh
#
#   Avec seuils personnalisés :
#   ./check_centreon_db.sh -w 10 -c 20 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_centreon_db.sh -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_centreon_db]=/usr/lib/nagios/plugins/check_centreon_db.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_centreon_db -a $_SERVICEWARNING$ $_SERVICECRITICAL$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_centreon_db : /usr/lib/nagios/plugins/check_centreon_db.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_centreon_db!$_SERVICEWARNING$!$_SERVICECRITICAL$
#
# =============================================================================
# =============================================================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"
readonly VERSION="1.3"
readonly CREDENTIALS_FILE="/etc/centreon/db_credentials.conf"

WARN=10
CRIT=20
TIMEOUT=15

usage() {
    echo "Usage: ${PROGNAME} [-w <warn_gb>] [-c <crit_gb>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -w  Seuil WARNING taille base centreon_storage en GB (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL taille base centreon_storage en GB (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Credentials : ${CREDENTIALS_FILE}"
    exit $UNKNOWN
}

while getopts "w:c:t:h" opt; do
    case "${opt}" in
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

# Vérification du fichier de credentials
if [[ ! -r "${CREDENTIALS_FILE}" ]]; then
    echo "UNKNOWN - Fichier de credentials introuvable : ${CREDENTIALS_FILE}"
    exit $UNKNOWN
fi

source "${CREDENTIALS_FILE}"

DB_HOST="${DB_HOST:-localhost}"
DB_PORT="${DB_PORT:-3306}"
DB_USER="${DB_USER:-centreon}"
DB_PASSWORD="${DB_PASSWORD:-}"

if [[ -z "${DB_PASSWORD}" ]]; then
    echo "UNKNOWN - Mot de passe DB manquant dans ${CREDENTIALS_FILE}"
    exit $UNKNOWN
fi

if ! command -v mysql &>/dev/null; then
    echo "UNKNOWN - Commande 'mysql' introuvable"
    exit $UNKNOWN
fi

# Fonction pour exécuter une requête SQL
sql_query() {
    MYSQL_PWD="${DB_PASSWORD}" timeout "${TIMEOUT}" mysql -h "${DB_HOST}" -P "${DB_PORT}" \
        -u "${DB_USER}" \
        --connect-timeout=5 \
        -N -e "$1" 2>/dev/null
}

# Vérification de la connexion
if ! sql_query "SELECT 1" &>/dev/null; then
    echo "CRITICAL - Connexion MariaDB Centreon impossible (${DB_HOST}:${DB_PORT})"
    exit $CRITICAL
fi

# Taille de la base centreon
taille_centreon_mb=$(sql_query "SELECT ROUND(SUM(data_length + index_length) / 1024 / 1024, 1) \
    FROM information_schema.TABLES WHERE table_schema='centreon';" 2>/dev/null) || taille_centreon_mb=0
taille_centreon_mb=${taille_centreon_mb:-0}

# Taille de la base centreon_storage
taille_storage_mb=$(sql_query "SELECT ROUND(SUM(data_length + index_length) / 1024 / 1024, 1) \
    FROM information_schema.TABLES WHERE table_schema='centreon_storage';" 2>/dev/null) || taille_storage_mb=0
taille_storage_mb=${taille_storage_mb:-0}

taille_centreon_gb=$(LC_ALL=C awk -v m="${taille_centreon_mb}" 'BEGIN { printf "%.2f", m / 1024 }')
taille_storage_gb=$(LC_ALL=C awk -v m="${taille_storage_mb}" 'BEGIN { printf "%.2f", m / 1024 }')

# Taille de la table data_bin (métriques RRD)
taille_databin_mb=$(sql_query "SELECT ROUND((data_length + index_length) / 1024 / 1024, 1) \
    FROM information_schema.TABLES \
    WHERE table_schema='centreon_storage' AND table_name='data_bin';" 2>/dev/null) || taille_databin_mb=0
taille_databin_mb=${taille_databin_mb:-0}

# Slow queries (depuis le démarrage)
slow_queries=$(sql_query "SHOW GLOBAL STATUS LIKE 'Slow_queries';" 2>/dev/null | awk '{print $2}') || slow_queries=0
slow_queries=${slow_queries:-0}

perfdata="'taille_centreon_gb'=${taille_centreon_gb};${WARN};${CRIT};0; 'taille_storage_gb'=${taille_storage_gb};${WARN};${CRIT};0; 'databin_mb'=${taille_databin_mb}"

# Conversion GB pour comparaison entière
taille_storage_gb_int=$(echo "${taille_storage_gb}" | awk '{printf "%d", $1}')
taille_centreon_gb_int=$(echo "${taille_centreon_gb}" | awk '{printf "%d", $1}')

if (( taille_storage_gb_int >= CRIT )) || (( taille_centreon_gb_int >= CRIT )); then
    echo "CRITICAL - Bases Centreon volumineuses : centreon=${taille_centreon_gb}GB, storage=${taille_storage_gb}GB, data_bin=${taille_databin_mb}MB | ${perfdata}"
    exit $CRITICAL
elif (( taille_storage_gb_int >= WARN )) || (( taille_centreon_gb_int >= WARN )); then
    echo "WARNING - Bases Centreon : centreon=${taille_centreon_gb}GB, storage=${taille_storage_gb}GB, data_bin=${taille_databin_mb}MB | ${perfdata}"
    exit $WARNING
fi

echo "OK - Bases Centreon : centreon=${taille_centreon_gb}GB, storage=${taille_storage_gb}GB, data_bin=${taille_databin_mb}MB, slow_queries=${slow_queries} | ${perfdata}"
exit $OK
