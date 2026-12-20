#!/bin/bash
# =============================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# check_predictif_logs - Prédiction croissance /var/log
# Nom     : check_predictif_logs.sh
# Version : 2.1 - Correction codes retour Nagios (seuils renommés)
# =============================================
# EXEMPLES D'UTILISATION :
#
#   Prédiction sur /var/log avec seuils par défaut :
#   ./check_predictif_logs.sh -p /var/log
#
#   Avec seuils et fenêtre d'alerte personnalisés :
#   ./check_predictif_logs.sh -p /var/log -w 80 -c 90 -d 30 -h 60
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_predictif_logs.sh -p $_SERVICELOGPATH$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_predictif_logs]=/usr/lib/nagios/plugins/check_predictif_logs.sh -p $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_predictif_logs -a $_SERVICELOGPATH$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_predictif_logs : /usr/lib/nagios/plugins/check_predictif_logs.sh -p $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_predictif_logs!$_SERVICELOGPATH$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================
# =============================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
seuil_warning=85
seuil_critical=95
DAYS_ALERT=30
HISTORY_DAYS=60
CACHE_DIR="/var/cache/centreon"

while getopts ":p:w:c:d:h:" opt; do
    case $opt in
        p) LOG_PATH="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        d) DAYS_ALERT="$OPTARG" ;;
        h) HISTORY_DAYS="$OPTARG" ;;
        *) echo "Usage: $0 -p <chemin> [-w %] [-c %] [-d jours_alerte] [-h jours_historique]"; exit $UNKNOWN ;;
    esac
done

[[ -z "$LOG_PATH" ]] && LOG_PATH="/var/log"
CACHE_FILE="${CACHE_DIR}/predictif_logs_$(echo "$LOG_PATH" | tr '/ ' '_').dat"
mkdir -p "$CACHE_DIR"

CURRENT_USED=$(du -sk "$LOG_PATH" 2>/dev/null | awk '{print $1}' || echo 0)
CURRENT_TOTAL=$(df -k "$LOG_PATH" | awk 'NR==2 {print $2}')
CURRENT_DATE=$(date +%s)

# Mise à jour historique
echo "$CURRENT_DATE|$CURRENT_USED" >> "$CACHE_FILE"

# Nettoyage
awk -v limit=$((CURRENT_DATE - HISTORY_DAYS*86400)) '$1 >= limit' "$CACHE_FILE" > "${CACHE_FILE}.tmp" && mv "${CACHE_FILE}.tmp" "$CACHE_FILE"

NB_MESURES=$(wc -l < "$CACHE_FILE")

if [[ $NB_MESURES -lt 5 ]]; then
    echo "UNKNOWN - Données insuffisantes ($NB_MESURES/5 mesures) | 'used'=${CURRENT_USED}KB"
    exit $UNKNOWN
fi

# === Régression linéaire avec awk ===
read -r SLOPE INTERCEPT < <(awk -F'|' '
    BEGIN { n=0; sumx=0; sumy=0; sumxy=0; sumx2=0 }
    {
        n++; x=$1; y=$2;
        sumx += x; sumy += y; sumxy += x*y; sumx2 += x*x;
    }
    END {
        if (n<2) { print 0, 0; exit }
        slope = (n*sumxy - sumx*sumy) / (n*sumx2 - sumx*sumx);
        intercept = (sumy - slope*sumx)/n;
        printf "%.2f %.2f", slope, intercept;
    }
' "$CACHE_FILE")

# Conversion en jours (timestamp)
GROWTH_PER_DAY=$(awk "BEGIN {print int($SLOPE * 86400)}")  # octets par jour

# Projection
DAYS_TO_WARNING=$(( (CURRENT_TOTAL * seuil_warning / 100 - CURRENT_USED) / (GROWTH_PER_DAY > 0 ? GROWTH_PER_DAY : 1) ))
DAYS_TO_CRITICAL=$(( (CURRENT_TOTAL * seuil_critical / 100 - CURRENT_USED) / (GROWTH_PER_DAY > 0 ? GROWTH_PER_DAY : 1) ))

# Détermination du statut
if [[ $GROWTH_PER_DAY -le 0 ]]; then
    STATUS="OK"
    MSG="Pas de croissance ou décroissance détectée"
elif [[ $DAYS_TO_CRITICAL -le $DAYS_ALERT && $DAYS_TO_CRITICAL -gt 0 ]]; then
    STATUS="CRITICAL"
    MSG="Logs saturés dans ${DAYS_TO_CRITICAL} jours"
elif [[ $DAYS_TO_WARNING -le $DAYS_ALERT && $DAYS_TO_WARNING -gt 0 ]]; then
    STATUS="WARNING"
    MSG="Logs saturés dans ${DAYS_TO_WARNING} jours"
else
    STATUS="OK"
    MSG="Croissance stable (${DAYS_TO_CRITICAL} jours avant critique)"
fi

PERFDATA="'used'=${CURRENT_USED}KB;$((${CURRENT_TOTAL}*seuil_warning/100));$((${CURRENT_TOTAL}*seuil_critical/100));0;${CURRENT_TOTAL} "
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
