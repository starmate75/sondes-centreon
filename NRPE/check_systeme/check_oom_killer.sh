#!/usr/bin/env bash
# =============================================================================
# NOM         : check_oom_killer.sh
# DESCRIPTION : Détecte les événements OOM Killer dans dmesg et les logs kernel
# USAGE       : check_oom_killer.sh [-w <warn>] [-c <crit>] [-m <heures>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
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
#   $USER1$/check_oom_killer.sh -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$ -m $_SERVICEWINDOW$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_oom_killer]=/usr/lib/nagios/plugins/check_oom_killer.sh -w $ARG1$ -c $ARG2$ -m $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_oom_killer -a $_SERVICEWARNING$ $_SERVICECRITICAL$ $_SERVICEWINDOW$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_oom_killer : /usr/lib/nagios/plugins/check_oom_killer.sh -w $ARG1$ -c $ARG2$ -m $ARG3$
#   Commande Centreon :
#   check_oom_killer!$_SERVICEWARNING$!$_SERVICECRITICAL$!$_SERVICEWINDOW$
#
# =============================================================================
# =============================================================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"
readonly VERSION="1.2"

# Valeurs par défaut
WARN=1
CRIT=5
HEURES=24
TIMEOUT=30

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

[[ "${HEURES}" =~ ^[0-9]+$ && "${WARN}" =~ ^[0-9]+$ && "${CRIT}" =~ ^[0-9]+$ ]] || {
    echo "UNKNOWN - Seuils et fenêtre doivent être des entiers positifs"
    exit $UNKNOWN
}

# Messages du noyau sur la fenêtre : journal systemd s'il est lisible, sinon dmesg.
# Un journal illisible ne rend rien, comme un journal sans OOM : on vérifie donc
# d'abord qu'il livre au moins une ligne
if [[ -n "$(timeout "${TIMEOUT}" journalctl -k -q -n 1 --no-pager 2>/dev/null)" ]]; then
    messages_noyau=$(timeout "${TIMEOUT}" journalctl -k -q --since "-${HEURES}hours" --no-pager 2>/dev/null) || {
        echo "UNKNOWN - Lecture du journal du noyau interrompue"
        exit $UNKNOWN
    }
elif messages_noyau=$(timeout "${TIMEOUT}" dmesg 2>/dev/null) || messages_noyau=$(timeout "${TIMEOUT}" sudo -n dmesg 2>/dev/null); then
    # Horodatage en secondes depuis le démarrage : on ne garde que la fenêtre
    read -r duree_marche _ < /proc/uptime
    messages_noyau=$(awk -v limite="$(( ${duree_marche%.*} - HEURES * 3600 ))" '
        match($0, /^\[ *[0-9]+/) { t = substr($0, 2, RLENGTH - 1) + 0; if (t >= limite) print }' <<< "${messages_noyau}")
else
    echo "UNKNOWN - Ni le journal du noyau ni dmesg ne sont lisibles par $(id -un) (groupe systemd-journal requis)"
    exit $UNKNOWN
fi

# « Killed process » : une ligne et une seule par processus tué, quel que soit le noyau
nb_oom=$(grep -ci "killed process" <<< "${messages_noyau}")
processus_tues=$(grep -oiP "killed process \d+ \(\K[^)]+" <<< "${messages_noyau}" | sort -u | paste -sd, -)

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
