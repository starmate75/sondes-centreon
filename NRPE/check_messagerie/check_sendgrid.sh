#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sendgrid.sh
# Description : Récupère et surveille une métrique des statistiques SendGrid
# Date        : 2026-05-12
# Version     : 1.2
# Usage       : ./check_sendgrid.sh <metrique> [seuil_warning] [seuil_critical]
#               Exemple Centreon : $USER1$/check_sendgrid.sh $ARG1$ $ARG2$ $ARG3$
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Surveillance des bounces :
#   ./check_sendgrid.sh bounces 10 50
#
#   Surveillance des spamreports :
#   ./check_sendgrid.sh spam_reports 5 20
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sendgrid.sh $ARG1$ $ARG2$ $ARG3$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_sendgrid]=/usr/lib/nagios/plugins/check_sendgrid.sh $ARG1$ $ARG2$ $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_sendgrid -a $ARG1$ $ARG2$ $ARG3$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_sendgrid : /usr/lib/nagios/plugins/check_sendgrid.sh $ARG1$ $ARG2$ $ARG3$
#   Commande Centreon :
#   check_sendgrid!$ARG1$!$ARG2$!$ARG3$
#
#   Prérequis : /etc/centreon/sendgrid_credentials.conf contenant TOKEN_SENDGRID
#   (modèle : sendgrid_credentials.conf.exemple)
#
# =============================================================================
# =============================================================================

# ── Configuration ─────────────────────────────────────────────────────────────

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly FICHIER_CREDENTIALS="/etc/centreon/sendgrid_credentials.conf"
readonly SCRIPT_SENDGRID="/usr/lib/centreon/plugins/supervise_send_grid.py"

# ── Paramètres Centreon ───────────────────────────────────────────────────────
METRIQUE="${1:-}"
SEUIL_WARNING="${2:-}"
SEUIL_CRITICAL="${3:-}"

if [[ -z "$METRIQUE" ]]; then
    echo "UNKNOWN - METRIC manquante | 'value'=0"
    exit $UNKNOWN
fi

if [[ ! -r "$FICHIER_CREDENTIALS" ]]; then
    echo "UNKNOWN - Fichier credentials introuvable ou illisible : ${FICHIER_CREDENTIALS}"
    exit $UNKNOWN
fi
# shellcheck source=/dev/null
source "$FICHIER_CREDENTIALS"
if [[ -z "${TOKEN_SENDGRID:-}" ]]; then
    echo "UNKNOWN - Variable TOKEN_SENDGRID absente de ${FICHIER_CREDENTIALS}"
    exit $UNKNOWN
fi

# Exécution du script SendGrid
SORTIE=$(
    python3 "$SCRIPT_SENDGRID" \
        -t "$TOKEN_SENDGRID" \
        --emailstats 2>/dev/null
)

# Récupération de la ligne de stats la plus récente
LIGNE_STATS=$(echo "$SORTIE" | grep ':' | grep -v "Statistic for" | tail -n 1)

# Extraction de la valeur de la métrique demandée
VALEUR=0
if [[ -n "$LIGNE_STATS" ]]; then
    VALEUR=$(echo "$LIGNE_STATS" | \
        grep -oE "(^|[[:space:]])${METRIQUE}:[[:space:]]*[0-9]+" | \
        head -n 1 | \
        cut -d':' -f2 | tr -d ' ')
fi

VALEUR="${VALEUR:-0}"

# Évaluation des seuils
STATUS=$OK
STATUSTXT="OK"

if [[ -n "$SEUIL_CRITICAL" && "$VALEUR" -ge "$SEUIL_CRITICAL" ]]; then
    STATUS=$CRITICAL
    STATUSTXT="CRITICAL"
elif [[ -n "$SEUIL_WARNING" && "$VALEUR" -ge "$SEUIL_WARNING" ]]; then
    STATUS=$WARNING
    STATUSTXT="WARNING"
fi

echo "${STATUSTXT} - ${METRIQUE}: ${VALEUR} | '${METRIQUE}'=${VALEUR};${SEUIL_WARNING};${SEUIL_CRITICAL}"
exit $STATUS
