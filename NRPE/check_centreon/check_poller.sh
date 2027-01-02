#!/usr/bin/env bash
# =============================================================================
# NOM         : check_poller.sh
# DESCRIPTION : Vérifie la charge et la réactivité d'un poller Centreon distant
# USAGE       : check_poller.sh -H <poller_host> [-u <user>] [-w <warn_checks>]
#               [-c <crit_checks>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification d'un poller distant :
#   ./check_poller.sh -H 192.0.2.185
#
#   Avec utilisateur SSH et seuils personnalisés :
#   ./check_poller.sh -H 192.0.2.185 -u centreon -w 300 -c 1000
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_poller.sh -H $HOSTADDRESS$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_poller]=/usr/lib/nagios/plugins/check_poller.sh -H $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_poller -a $HOSTADDRESS$ $_SERVICEWARNING$ $_SERVICECRITICAL$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_poller : /usr/lib/nagios/plugins/check_poller.sh -H $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_poller!$HOSTADDRESS$!$_SERVICEWARNING$!$_SERVICECRITICAL$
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

WARN=500
CRIT=2000
TIMEOUT=15
HOST=""
SSH_USER="centreon"
LATENCE_WARN=10
LATENCE_CRIT=30

usage() {
    echo "Usage: ${PROGNAME} -H <poller_host> [-u <user>] [-w <warn_checks>]"
    echo "       [-c <crit_checks>] [-W <warn_latence_s>] [-C <crit_latence_s>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -H  Hôte du poller (IP ou FQDN)"
    echo "  -u  Utilisateur SSH (défaut: centreon)"
    echo "  -w  Seuil WARNING checks en attente (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL checks en attente (défaut: ${CRIT})"
    echo "  -W  Seuil WARNING latence seconds (défaut: ${LATENCE_WARN})"
    echo "  -C  Seuil CRITICAL latence seconds (défaut: ${LATENCE_CRIT})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "H:u:w:c:W:C:t:h" opt; do
    case "${opt}" in
        H) HOST="${OPTARG}" ;;
        u) SSH_USER="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        W) LATENCE_WARN="${OPTARG}" ;;
        C) LATENCE_CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if [[ -z "${HOST}" ]]; then
    echo "UNKNOWN - Hôte poller manquant (-H)"
    exit $UNKNOWN
fi

# Test de connectivité SSH et mesure de la latence
ts_debut=$(date +%s%N)
ssh_test=$(timeout "${TIMEOUT}" ssh -o ConnectTimeout=5 \
    -o StrictHostKeyChecking=no \
    -o BatchMode=yes \
    "${SSH_USER}@${HOST}" "echo OK" 2>/dev/null) || {
    echo "CRITICAL - Poller ${HOST} inaccessible via SSH | 'checks_attente'=0;${WARN};${CRIT} 'latence_s'=0;${LATENCE_WARN};${LATENCE_CRIT}"
    exit $CRITICAL
}
ts_fin=$(date +%s%N)
latence_ms=$(( (ts_fin - ts_debut) / 1000000 ))
latence_s=$(( latence_ms / 1000 ))

if [[ "${ssh_test}" != "OK" ]]; then
    echo "CRITICAL - Poller ${HOST} : réponse SSH inattendue"
    exit $CRITICAL
fi

# Vérification du service centengine sur le poller
statut_engine=$(timeout "${TIMEOUT}" ssh -o ConnectTimeout=5 \
    -o StrictHostKeyChecking=no \
    -o BatchMode=yes \
    "${SSH_USER}@${HOST}" "systemctl is-active centengine 2>/dev/null" 2>/dev/null) || statut_engine="inconnu"

if [[ "${statut_engine}" != "active" ]]; then
    echo "CRITICAL - Poller ${HOST} : centengine arrêté (${statut_engine}) | 'checks_attente'=0;${WARN};${CRIT} 'latence_s'=${latence_s};${LATENCE_WARN};${LATENCE_CRIT}"
    exit $CRITICAL
fi

# Checks en attente : ordonnancés, actifs, et dont l'heure prévue est dépassée de
# plus de 60 s au moment où le moteur a écrit status.dat
checks_attente=$(timeout "${TIMEOUT}" ssh -o ConnectTimeout=5 \
    -o StrictHostKeyChecking=no \
    -o BatchMode=yes \
    "${SSH_USER}@${HOST}" 'f=$(sed -n "s/^status_file=//p" /etc/centreon-engine/centengine.cfg 2>/dev/null || sudo -n sed -n "s/^status_file=//p" /etc/centreon-engine/centengine.cfg 2>/dev/null)
        f=${f:-/var/log/centreon-engine/status.dat}
        { cat "$f" 2>/dev/null || sudo -n cat "$f" 2>/dev/null; } | awk -F= "
            /^[ \t]*created=/ { cree = \$2 }
            /^(host|service)status [{]/ { objet = 1; prevu = 0; actif = 0; ordonnance = 0 }
            /^[ \t]*next_check=/ { prevu = \$2 }
            /^[ \t]*active_checks_enabled=/ { actif = \$2 }
            /^[ \t]*should_be_scheduled=/ { ordonnance = \$2 }
            /^[ \t]*[}]/ { if (objet) { total++; if (actif && ordonnance && prevu > 0 && prevu < cree - 60) n++ } objet = 0 }
            END { if (cree && total) print n + 0 }"' 2>/dev/null)

if ! [[ "${checks_attente}" =~ ^[0-9]+$ ]]; then
    echo "UNKNOWN - Poller ${HOST} : status.dat du moteur illisible par ${SSH_USER} | 'latence_s'=${latence_s};${LATENCE_WARN};${LATENCE_CRIT};0;"
    exit $UNKNOWN
fi

perfdata="'checks_attente'=${checks_attente};${WARN};${CRIT};0; 'latence_s'=${latence_s};${LATENCE_WARN};${LATENCE_CRIT};0;"

if (( checks_attente >= CRIT )); then
    echo "CRITICAL - Poller ${HOST} surchargé : ${checks_attente} checks en attente (latence SSH: ${latence_ms}ms) | ${perfdata}"
    exit $CRITICAL
elif (( checks_attente >= WARN )); then
    echo "WARNING - Poller ${HOST} chargé : ${checks_attente} checks en attente | ${perfdata}"
    exit $WARNING
elif (( latence_s >= LATENCE_CRIT )); then
    echo "CRITICAL - Poller ${HOST} : latence SSH critique ${latence_s}s | ${perfdata}"
    exit $CRITICAL
elif (( latence_s >= LATENCE_WARN )); then
    echo "WARNING - Poller ${HOST} : latence SSH élevée ${latence_s}s | ${perfdata}"
    exit $WARNING
fi

echo "OK - Poller ${HOST} opérationnel, ${checks_attente} check(s) en attente, latence SSH: ${latence_ms}ms | ${perfdata}"
exit $OK
