#!/bin/bash
# =============================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# check_predictif_base_mysql - Prédiction taille base MySQL/MariaDB
# Nom     : check_predictif_taille_bdd_mariadb.sh
# Version : 2.3 - Correction codes retour Nagios (seuils renommés)
# =============================================
# Pour MySQL / MariaDB :
# Recommandé : créer le fichier /etc/mysql/.centreon.cnf avec :
#
# [client]
# user=centreon_ro
# password=VotreMotDePasseIci
#
# Puis : chmod 600 /etc/mysql/.centreon.cnf
# =============================================
# EXEMPLES D'UTILISATION :
#
#   Prédiction sur la base centreon_storage :
#   ./check_predictif_taille_bdd_mariadb.sh -D centreon_storage -u centreon_ro
#
#   Avec fichier credentials et seuils personnalisés :
#   ./check_predictif_taille_bdd_mariadb.sh -D mydb -u nagios -f /etc/mysql/.centreon.cnf -w 75 -c 85
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_predictif_taille_bdd_mariadb.sh -D $_SERVICEDBNAME$$ -u $_SERVICEDBUSER$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_predictif_taille_bdd_mariadb]=/usr/lib/nagios/plugins/check_predictif_taille_bdd_mariadb.sh -D $ARG1$ -u $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_predictif_taille_bdd_mariadb -a $_SERVICEDBNAME$$ $_SERVICEDBUSER$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_predictif_taille_bdd_mariadb : /usr/lib/nagios/plugins/check_predictif_taille_bdd_mariadb.sh -D $ARG1$ -u $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   check_predictif_taille_bdd_mariadb!$_SERVICEDBNAME$$!$_SERVICEDBUSER$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================
# ===================================================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
seuil_warning=80
seuil_critical=90
DAYS_ALERT=45
HISTORY_DAYS=60
CACHE_DIR="/var/cache/centreon"
DB_TYPE="mysql"

while getopts ":D:u:f:w:c:d:h:" opt; do
    case $opt in
        D) DB_NAME="$OPTARG" ;;
        u) USER="$OPTARG" ;;
        f) PASSFILE="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        d) DAYS_ALERT="$OPTARG" ;;
        h) HISTORY_DAYS="$OPTARG" ;;
        *) echo "Usage: $0 -D <database> -u <user> [-f <passfile>] [-w %] [-c %] [-d jours]"; exit $UNKNOWN ;;
    esac
done

[[ -z "$DB_NAME" || -z "$USER" ]] && { echo "UNKNOWN - Paramètres -D et -u obligatoires"; exit $UNKNOWN; }

CACHE_FILE="${CACHE_DIR}/predictif_mysql_${DB_NAME}.dat"
mkdir -p "$CACHE_DIR"
CURRENT_DATE=$(date +%s)

# Récupération de la taille de la base
PASSWORD_OPT=""
[[ -n "$PASSFILE" ]] && PASSWORD_OPT="--defaults-extra-file=$PASSFILE"

SIZE_KB=$(timeout 30 mysql $PASSWORD_OPT -u"$USER" -e "
    SELECT ROUND(SUM(data_length + index_length)/1024)
    FROM information_schema.tables 
    WHERE table_schema = '$DB_NAME';" 2>/dev/null | tail -1)

[[ -z "$SIZE_KB" || "$SIZE_KB" == "NULL" ]] && { echo "UNKNOWN - Impossible de récupérer la taille de la base $DB_NAME"; exit $UNKNOWN; }

# ====================== CALCUL PRÉDICTIF ======================

echo "$CURRENT_DATE|$SIZE_KB" >> "$CACHE_FILE"

# Nettoyage historique
awk -v limit=$((CURRENT_DATE - HISTORY_DAYS*86400)) '$1 >= limit' "$CACHE_FILE" > "${CACHE_FILE}.tmp" && mv "${CACHE_FILE}.tmp" "$CACHE_FILE"

NB_MESURES=$(wc -l < "$CACHE_FILE")
if [[ $NB_MESURES -lt 5 ]]; then
    echo "UNKNOWN - Données insuffisantes ($NB_MESURES mesures) | 'size'=${SIZE_KB}KB"
    exit $UNKNOWN
fi

# Régression linéaire
read -r SLOPE INTERCEPT < <(awk -F'|' '
    BEGIN { n=0; sumx=0; sumy=0; sumxy=0; sumx2=0 }
    { n++; x=$1; y=$2; sumx+=x; sumy+=y; sumxy+=x*y; sumx2+=x*x }
    END {
        if (n<3) { print 0, 0; exit }
        slope = (n*sumxy - sumx*sumy) / (n*sumx2 - sumx*sumx);
        intercept = (sumy - slope*sumx)/n;
        printf "%.2f %.2f", slope, intercept;
    }
' "$CACHE_FILE")

GROWTH_PER_DAY=$(awk "BEGIN {print int($SLOPE * 86400)}")

MAX_SIZE_KB=$(df -k /var/lib | awk 'NR==2 {print $2}')

DAYS_TO_WARNING=$(( (MAX_SIZE_KB * seuil_warning / 100 - SIZE_KB) / (GROWTH_PER_DAY > 0 ? GROWTH_PER_DAY : 1) ))
DAYS_TO_CRITICAL=$(( (MAX_SIZE_KB * seuil_critical / 100 - SIZE_KB) / (GROWTH_PER_DAY > 0 ? GROWTH_PER_DAY : 1) ))

if [[ $GROWTH_PER_DAY -le 0 ]]; then
    STATUS="OK"
    MSG="Base ${DB_NAME} stable ou en diminution"
elif [[ $DAYS_TO_CRITICAL -le $DAYS_ALERT && $DAYS_TO_CRITICAL -gt 0 ]]; then
    STATUS="CRITICAL"
    MSG="Base ${DB_NAME} saturée dans ${DAYS_TO_CRITICAL} jours"
elif [[ $DAYS_TO_WARNING -le $DAYS_ALERT && $DAYS_TO_WARNING -gt 0 ]]; then
    STATUS="WARNING"
    MSG="Base ${DB_NAME} saturée dans ${DAYS_TO_WARNING} jours"
else
    STATUS="OK"
    MSG="Base ${DB_NAME} - Croissance normale"
fi

PERFDATA="'size'=${SIZE_KB}KB;;;0;${MAX_SIZE_KB} "
PERFDATA+="'growth_day'=${GROWTH_PER_DAY}KB/d;;;0 "
PERFDATA+="'days_to_warn'=${DAYS_TO_WARNING}j;;;0 "
PERFDATA+="'days_to_crit'=${DAYS_TO_CRITICAL}j;;;0 "

echo "$STATUS - $MSG | $PERFDATA"
case $STATUS in
    OK)       exit $OK ;;
    WARNING)  exit $WARNING ;;
    CRITICAL) exit $CRITICAL ;;
    *)        exit $UNKNOWN ;;
esac
