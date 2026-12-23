#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sendgrid.sh
# Description : Récupère et surveille une métrique des statistiques SendGrid
# Date        : 2026-12-23
# Version     : 2.0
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
readonly API_SENDGRID="${API_SENDGRID:-https://api.sendgrid.com}"

# ── Paramètres Centreon ───────────────────────────────────────────────────────
METRIQUE="${1:-}"
SEUIL_WARNING="${2:-}"
SEUIL_CRITICAL="${3:-}"

if [[ "$METRIQUE" == "-h" ]]; then
    echo "Usage: $(basename "$0") <metrique> [seuil_warning] [seuil_critical]"
    echo "  metrique : bounces, spam_reports, blocks, delivered, opens, deferred, requests…"
    exit $UNKNOWN
fi
if [[ -z "$METRIQUE" ]]; then
    echo "UNKNOWN - Métrique manquante (premier argument)"
    exit $UNKNOWN
fi

if [[ ! -r "$FICHIER_CREDENTIALS" ]]; then
    echo "UNKNOWN - Fichier credentials introuvable ou illisible : ${FICHIER_CREDENTIALS}"
    exit $UNKNOWN
fi
for OUTIL in curl jq; do
    command -v "$OUTIL" >/dev/null 2>&1 || { echo "UNKNOWN - ${OUTIL} introuvable"; exit $UNKNOWN; }
done
# shellcheck source=/dev/null
source "$FICHIER_CREDENTIALS"
# Les deux sondes SendGrid partagent ce fichier : l'un ou l'autre nom convient
TOKEN_SENDGRID="${TOKEN_SENDGRID:-${SENDGRID_API_KEY:-}}"
if [[ -z "$TOKEN_SENDGRID" ]]; then
    echo "UNKNOWN - Variable TOKEN_SENDGRID absente de ${FICHIER_CREDENTIALS}"
    exit $UNKNOWN
fi

# Le jeton passe par un descripteur de fichier : la liste des processus ne le montre pas
REPONSE=$(curl -s -S --max-time 30 -w '\n%{http_code}' \
    --config <(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN_SENDGRID") \
    "${API_SENDGRID}/v3/stats?aggregated_by=day&start_date=$(date -d yesterday +%F)" 2>&1)
if (( $? != 0 )); then
    echo "CRITICAL - API SendGrid injoignable ($(tr '|\n' '/ ' <<< "$REPONSE" | cut -c1-140))"
    exit $CRITICAL
fi
CODE_HTTP=${REPONSE##*$'\n'}
REPONSE=${REPONSE%$'\n'*}
case $CODE_HTTP in
    200) ;;
    401|403) echo "UNKNOWN - Jeton SendGrid refusé (HTTP ${CODE_HTTP}), droit « Stats » en lecture à vérifier"; exit $UNKNOWN ;;
    *) echo "UNKNOWN - Réponse HTTP ${CODE_HTTP} de l'API SendGrid"; exit $UNKNOWN ;;
esac

# Dernier jour de statistiques rendu
VALEUR=$(jq -r --arg m "$METRIQUE" 'max_by(.date) | [.stats[].metrics[$m] | numbers] | if length > 0 then add else empty end' <<< "$REPONSE" 2>/dev/null)
if ! [[ "$VALEUR" =~ ^[0-9]+$ ]]; then
    echo "UNKNOWN - Métrique ${METRIQUE} absente de la réponse de SendGrid"
    exit $UNKNOWN
fi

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
