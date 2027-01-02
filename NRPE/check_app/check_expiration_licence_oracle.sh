#!/usr/bin/env bash
# =============================================================================
# NOM         : check_expiration_licence_oracle.sh
# DESCRIPTION : Vérifie l'expiration d'une licence Oracle FlexLM via lmutil
# USAGE       : check_expiration_licence_oracle.sh [-w <jours_warn>] [-c <jours_crit>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (30j/7j) :
#   ./check_expiration_licence_oracle.sh
#
#   Avec seuils personnalisés :
#   ./check_expiration_licence_oracle.sh -w 60 -c 14
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_expiration_licence_oracle.sh -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_expiration_licence_oracle]=/usr/lib/nagios/plugins/check_expiration_licence_oracle.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_expiration_licence_oracle -a $_SERVICEWARNING$ $_SERVICECRITICAL$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_expiration_licence_oracle : /usr/lib/nagios/plugins/check_expiration_licence_oracle.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_expiration_licence_oracle!$_SERVICEWARNING$!$_SERVICECRITICAL$
#
# =============================================================================
# =============================================================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"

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

if ! command -v lmutil &>/dev/null; then
    echo "UNKNOWN - Commande 'lmutil' introuvable (Oracle FlexLM requis)"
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
        echo "CRITICAL - Licence Oracle expirée il y a $(( -jours )) jours : ${description} | ${perfdata}"
        exit $CRITICAL
    elif (( jours < CRIT )); then
        echo "CRITICAL - Expiration dans ${jours} jours : ${description} | ${perfdata}"
        exit $CRITICAL
    elif (( jours < WARN )); then
        echo "WARNING - Expiration dans ${jours} jours : ${description} | ${perfdata}"
        exit $WARNING
    else
        echo "OK - Licence Oracle valide, expire dans ${jours} jours : ${description} | ${perfdata}"
        exit $OK
    fi
}

lm_output=$(LC_ALL=C timeout 30 lmutil lmstat -a 2>/dev/null) || {
    echo "UNKNOWN - Impossible d'interroger lmutil"
    exit $UNKNOWN
}

# Date d'expiration la plus proche : chaque date est convertie avant d'être comparée,
# un tri du texte placerait 01/15/2028 avant 12/31/2026. FlexLM écrit « 31-dec-2027 »
# ou MM/JJ/AAAA ; « 1-jan-0 » (licence permanente) n'a pas quatre chiffres d'année
date_exp_iso=$(grep -oiE '\b([0-9]{1,2}/[0-9]{1,2}/[0-9]{4}|[0-9]{1,2}-[a-z]{3}-[0-9]{4})\b' <<< "${lm_output}" \
    | while IFS= read -r date_exp; do LC_ALL=C date -d "${date_exp}" +%Y-%m-%d 2>/dev/null; done | sort | head -1)

if [[ -z "${date_exp_iso}" ]]; then
    echo "UNKNOWN - Impossible de détecter une date d'expiration via lmutil"
    exit $UNKNOWN
fi

jours=$(jours_avant_expiration "${date_exp_iso}")
evaluer_expiration "${jours}" "Oracle FlexLM, date=${date_exp_iso}"
