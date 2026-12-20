#!/usr/bin/env bash
# =============================================================================
# NOM         : check_expiration_licence_rhel.sh
# DESCRIPTION : Vérifie l'expiration d'un abonnement RHEL via subscription-manager
# USAGE       : check_expiration_licence_rhel.sh [-w <jours_warn>] [-c <jours_crit>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-22
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (30j/7j) :
#   ./check_expiration_licence_rhel.sh
#
#   Avec seuils personnalisés :
#   ./check_expiration_licence_rhel.sh -w 60 -c 14
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_expiration_licence_rhel.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_expiration_licence_rhel]=/usr/lib/nagios/plugins/check_expiration_licence_rhel.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_expiration_licence_rhel -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_expiration_licence_rhel : /usr/lib/nagios/plugins/check_expiration_licence_rhel.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_expiration_licence_rhel!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME=$(basename "$0")

# Valeurs par défaut
WARN=30
CRIT=7

usage() {
    echo "Usage: ${PROGNAME} [-w <jours_warn>] [-c <jours_crit>] [-h]"
    echo ""
    echo "Options:"
    echo "  -w  Seuil WARNING en jours avant expiration (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL en jours avant expiration (défaut: ${CRIT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "w:c:h" opt; do
    case "${opt}" in
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if ! command -v subscription-manager &>/dev/null; then
    echo "UNKNOWN - Commande 'subscription-manager' introuvable"
    exit $UNKNOWN
fi

# Calcule le nombre de jours avant une date d'expiration
jours_avant_expiration() {
    local date_exp="$1"
    local ts_exp ts_now
    ts_exp=$(date -d "${date_exp}" +%s 2>/dev/null) || { echo "-1"; return; }
    ts_now=$(date +%s)
    echo $(( (ts_exp - ts_now) / 86400 ))
}

# Évaluation et sortie selon le nombre de jours restants
evaluer_expiration() {
    local jours="$1"
    local description="$2"
    local perfdata="'jours_restants'=${jours};${WARN};${CRIT};0;"

    if (( jours < 0 )); then
        echo "CRITICAL - Abonnement RHEL expiré il y a $(( -jours )) jours : ${description} | ${perfdata}"
        exit $CRITICAL
    elif (( jours < CRIT )); then
        echo "CRITICAL - Expiration dans ${jours} jours : ${description} | ${perfdata}"
        exit $CRITICAL
    elif (( jours < WARN )); then
        echo "WARNING - Expiration dans ${jours} jours : ${description} | ${perfdata}"
        exit $WARNING
    else
        echo "OK - Abonnement RHEL valide, expire dans ${jours} jours : ${description} | ${perfdata}"
        exit $OK
    fi
}

sm_output=$(subscription-manager list --consumed 2>/dev/null) || {
    echo "UNKNOWN - Impossible d'interroger subscription-manager"
    exit $UNKNOWN
}

if echo "${sm_output}" | grep -qi "No consumed subscription"; then
    echo "CRITICAL - Aucun abonnement RHEL actif | 'jours_restants'=-1;${WARN};${CRIT};;"
    exit $CRITICAL
fi

# Date d'expiration la plus proche
date_exp=$(echo "${sm_output}" | grep -i "end date" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}' | \
    sort | head -1) || true

if [[ -z "${date_exp}" ]]; then
    date_raw=$(echo "${sm_output}" | grep -i "end date" | grep -oE '[0-9]{1,2}/[0-9]{1,2}/[0-9]{4}' | \
        sort | head -1) || true
    if [[ -n "${date_raw}" ]]; then
        date_exp=$(date -d "${date_raw}" +%Y-%m-%d 2>/dev/null) || true
    fi
fi

if [[ -z "${date_exp}" ]]; then
    status=$(subscription-manager status 2>/dev/null | grep -i "overall status" | \
        awk -F: '{print $2}' | tr -d ' ') || true
    if echo "${status}" | grep -qi "current\|valid"; then
        echo "OK - Abonnement RHEL valide (date d'expiration non déterminée) | 'jours_restants'=0;${WARN};${CRIT};;"
        exit $OK
    else
        echo "CRITICAL - Abonnement RHEL invalide ou expiré : ${status} | 'jours_restants'=-1;${WARN};${CRIT};;"
        exit $CRITICAL
    fi
fi

jours=$(jours_avant_expiration "${date_exp}")
evaluer_expiration "${jours}" "RHEL subscription, date=${date_exp}"
