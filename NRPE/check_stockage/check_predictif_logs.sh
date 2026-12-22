#!/bin/bash
# =============================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# check_predictif_logs - Prédiction croissance /var/log
# Nom     : check_predictif_logs.sh
# Version : 2.2 - Correction codes retour Nagios (seuils renommés)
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
mkdir -p "$CACHE_DIR" 2>/dev/null

# Sous-répertoires illisibles ou fichiers disparus en cours de route : du rend un
# code d'erreur mais affiche quand même un total exploitable pour la tendance
CURRENT_USED=$(timeout 45 du -sk "$LOG_PATH" 2>/dev/null | awk '{print $1}')
[[ "$CURRENT_USED" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Taille de ${LOG_PATH} illisible ou calcul trop long"; exit $UNKNOWN; }
read -r CURRENT_TOTAL DISQUE_UTILISE < <(df -Pk "$LOG_PATH" 2>/dev/null | awk 'NR==2 {print $3 + $4, $3}')
[[ "${CURRENT_TOTAL:-0}" -gt 0 ]] || { echo "UNKNOWN - Occupation du système de fichiers de ${LOG_PATH} illisible"; exit $UNKNOWN; }
CURRENT_DATE=$(date +%s)

echo "$CURRENT_DATE|$CURRENT_USED" >> "$CACHE_FILE" 2>/dev/null || { echo "UNKNOWN - Historique non inscriptible : ${CACHE_FILE}"; exit $UNKNOWN; }
awk -F'|' -v limit=$((CURRENT_DATE - HISTORY_DAYS*86400)) '$1 + 0 >= limit' "$CACHE_FILE" > "${CACHE_FILE}.tmp" && mv "${CACHE_FILE}.tmp" "$CACHE_FILE"

NB_MESURES=$(wc -l < "$CACHE_FILE")
if [[ $NB_MESURES -lt 5 ]]; then
    echo "UNKNOWN - Données insuffisantes ($NB_MESURES/5 mesures) | 'used'=${CURRENT_USED}KB"
    exit $UNKNOWN
fi

# Régression linéaire centrée (les carrés d'horodatages dépassent la précision
# d'awk) ; croissance en Ko par jour
GROWTH_PER_DAY=$(awk -F'|' '
    { x[NR] = $1; y[NR] = $2; sx += $1; sy += $2 }
    END {
        mx = sx / NR; my = sy / NR
        for (i = 1; i <= NR; i++) { num += (x[i] - mx) * (y[i] - my); den += (x[i] - mx) ^ 2 }
        printf "%d", (den > 0) ? num / den * 86400 : 0
    }' "$CACHE_FILE")

# Marge restante sur le système de fichiers, que les journaux partagent avec le reste
MARGE_WARNING=$(( CURRENT_TOTAL * seuil_warning / 100 - DISQUE_UTILISE ))
MARGE_CRITICAL=$(( CURRENT_TOTAL * seuil_critical / 100 - DISQUE_UTILISE ))
DIVISEUR=$(( GROWTH_PER_DAY > 0 ? GROWTH_PER_DAY : 1 ))
DAYS_TO_WARNING=$(( MARGE_WARNING > 0 ? MARGE_WARNING / DIVISEUR : 0 ))
DAYS_TO_CRITICAL=$(( MARGE_CRITICAL > 0 ? MARGE_CRITICAL / DIVISEUR : 0 ))

if [[ $MARGE_CRITICAL -le 0 ]]; then
    STATUS="CRITICAL"
    MSG="Disque des journaux déjà au-delà de ${seuil_critical}%"
elif [[ $GROWTH_PER_DAY -gt 0 && $DAYS_TO_CRITICAL -le $DAYS_ALERT ]]; then
    STATUS="CRITICAL"
    MSG="Disque des journaux à ${seuil_critical}% dans ${DAYS_TO_CRITICAL} jour(s)"
elif [[ $MARGE_WARNING -le 0 ]]; then
    STATUS="WARNING"
    MSG="Disque des journaux déjà au-delà de ${seuil_warning}%"
elif [[ $GROWTH_PER_DAY -gt 0 && $DAYS_TO_WARNING -le $DAYS_ALERT ]]; then
    STATUS="WARNING"
    MSG="Disque des journaux à ${seuil_warning}% dans ${DAYS_TO_WARNING} jour(s)"
elif [[ $GROWTH_PER_DAY -le 0 ]]; then
    STATUS="OK"
    MSG="Pas de croissance des journaux"
else
    STATUS="OK"
    MSG="Croissance lente (${DAYS_TO_CRITICAL} jours avant ${seuil_critical}%)"
fi

PERFDATA="'used'=${CURRENT_USED}KB;$(( CURRENT_USED + MARGE_WARNING ));$(( CURRENT_USED + MARGE_CRITICAL ));0;${CURRENT_TOTAL} "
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
