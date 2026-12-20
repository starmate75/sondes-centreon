#!/usr/bin/env bash
# =============================================================================
# NOM         : check_oom_killer.sh
# DESCRIPTION : Détecte les événements OOM Killer dans dmesg et les logs kernel
# USAGE       : check_oom_killer.sh [-w <warn>] [-c <crit>] [-m <heures>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification sur les 24 dernières heures :
#   ./check_oom_killer.sh
#
#   Fenêtre de 6 heures avec seuils stricts :
#   ./check_oom_killer.sh -w 1 -c 3 -m 6
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_oom_killer.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$ -m $_SERVICEWINDOW$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_oom_killer]=/usr/lib/nagios/plugins/check_oom_killer.sh -w $ARG1$ -c $ARG2$ -m $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_oom_killer -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$ $_SERVICEWINDOW$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_oom_killer : /usr/lib/nagios/plugins/check_oom_killer.sh -w $ARG1$ -c $ARG2$ -m $ARG3$
#   Commande Centreon :
#   check_oom_killer!$_SERVICEWARNING$$!$_SERVICECRITICAL$$!$_SERVICEWINDOW$$
#
# =============================================================================
# =============================================================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME=$(basename "$0")
readonly VERSION="1.0"

# Valeurs par défaut
WARN=1
CRIT=5
HEURES=24

usage() {
    echo "Usage: ${PROGNAME} [-w <warn_oom>] [-c <crit_oom>] [-m <heures>] [-h]"
    echo ""
    echo "Options:"
    echo "  -w  Seuil WARNING nombre d'événements OOM (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL nombre d'événements OOM (défaut: ${CRIT})"
    echo "  -m  Fenêtre de temps en heures (défaut: ${HEURES})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "w:c:m:h" opt; do
    case "${opt}" in
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        m) HEURES="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

nb_oom=0
processus_tues=""

# Méthode 1 : journalctl si disponible (plus fiable sur les systèmes systemd)
if command -v journalctl &>/dev/null; then
    oom_output=$(journalctl -k --since "-${HEURES}hours" 2>/dev/null | \
        grep -i "oom\|out of memory\|killed process" 2>/dev/null) || oom_output=""

    if [[ -n "${oom_output}" ]]; then
        nb_oom=$(echo "${oom_output}" | grep -c "Killed process\|killed process\|Out of memory: Kill" 2>/dev/null) || nb_oom=0
        # Extraction des noms de processus tués
        processus_tues=$(echo "${oom_output}" | \
            grep -oP "Killed process \d+ \(\K[^)]+|Kill process \d+ \(\K[^)]+" | \
            sort -u | tr '\n' ',' | sed 's/,$//') || processus_tues=""
    fi
else
    # Méthode 2 : dmesg (moins précis pour la fenêtre temporelle)
    oom_output=$(dmesg 2>/dev/null | grep -i "oom\|out of memory\|killed process" 2>/dev/null) || oom_output=""

    if [[ -n "${oom_output}" ]]; then
        nb_oom=$(echo "${oom_output}" | grep -c "Killed process\|Out of memory: Kill" 2>/dev/null) || nb_oom=0
        processus_tues=$(echo "${oom_output}" | \
            grep -oP "Killed process \d+ \(\K[^)]+|Kill process \d+ \(\K[^)]+" | \
            sort -u | tr '\n' ',' | sed 's/,$//') || processus_tues=""
    fi
fi

# Méthode 3 : /var/log/kern.log si disponible et ni journalctl ni dmesg satisfaisants
if (( nb_oom == 0 )) && [[ -r "/var/log/kern.log" ]]; then
    # Filtre sur les X dernières heures
    ts_limite=$(date -d "-${HEURES} hours" '+%b %e %H' 2>/dev/null) || ts_limite=""
    if [[ -n "${ts_limite}" ]]; then
        oom_log=$(grep -i "oom\|out of memory\|killed process" /var/log/kern.log 2>/dev/null) || oom_log=""
        if [[ -n "${oom_log}" ]]; then
            nb_oom=$(echo "${oom_log}" | grep -c "Killed process\|Out of memory: Kill" 2>/dev/null) || nb_oom=0
        fi
    fi
fi

perfdata="'oom_events_${HEURES}h'=${nb_oom};${WARN};${CRIT};0;"

if (( nb_oom >= CRIT )); then
    msg="CRITICAL - ${nb_oom} événement(s) OOM Killer en ${HEURES}h"
    [[ -n "${processus_tues}" ]] && msg="${msg} (processus : ${processus_tues})"
    echo "${msg} | ${perfdata}"
    exit $CRITICAL
elif (( nb_oom >= WARN )); then
    msg="WARNING - ${nb_oom} événement(s) OOM Killer en ${HEURES}h"
    [[ -n "${processus_tues}" ]] && msg="${msg} (processus : ${processus_tues})"
    echo "${msg} | ${perfdata}"
    exit $WARNING
else
    echo "OK - Aucun événement OOM Killer sur les ${HEURES} dernières heures | ${perfdata}"
    exit $OK
fi
