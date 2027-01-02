#!/usr/bin/env bash
# =============================================================================
# NOM         : check_centreon_broker.sh
# DESCRIPTION : Vérifie l'état du Centreon Broker (cbd) et sa file d'événements
# USAGE       : check_centreon_broker.sh [-w <warn_queue>] [-c <crit_queue>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut :
#   ./check_centreon_broker.sh
#
#   Avec seuils personnalisés pour la file d'événements :
#   ./check_centreon_broker.sh -w 500 -c 5000
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_centreon_broker.sh -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_centreon_broker]=/usr/lib/nagios/plugins/check_centreon_broker.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_centreon_broker -a $_SERVICEWARNING$ $_SERVICECRITICAL$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_centreon_broker : /usr/lib/nagios/plugins/check_centreon_broker.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_centreon_broker!$_SERVICEWARNING$!$_SERVICECRITICAL$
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
readonly BROKER_STATS_FILE="/var/lib/centreon-broker/central-broker-master-stats.json"
readonly BROKER_LOG="/var/log/centreon-broker/central-broker-master.log"

WARN=1000
CRIT=10000
TIMEOUT=10

usage() {
    echo "Usage: ${PROGNAME} [-w <warn_queue>] [-c <crit_queue>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -w  Seuil WARNING file d'événements (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL file d'événements (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "w:c:t:h" opt; do
    case "${opt}" in
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

# Vérification du service cbd
if ! command -v systemctl &>/dev/null; then
    echo "UNKNOWN - systemctl non disponible"
    exit $UNKNOWN
fi

statut_cbd=$(timeout "${TIMEOUT}" systemctl is-active cbd 2>/dev/null) || statut_cbd="inconnu"

if [[ "${statut_cbd}" != "active" ]]; then
    echo "CRITICAL - Service cbd arrêté (statut: ${statut_cbd}) | 'queue_events'=0;${WARN};${CRIT}"
    exit $CRITICAL
fi

# Le fichier de statistiques est un tube nommé : cbd y écrit à chaque lecture
if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - jq est requis"
    exit $UNKNOWN
fi
if [[ ! -r "${BROKER_STATS_FILE}" ]]; then
    echo "UNKNOWN - Broker actif, statistiques illisibles par $(id -un) : ${BROKER_STATS_FILE}"
    exit $UNKNOWN
fi
statistiques=$(timeout "${TIMEOUT}" cat "${BROKER_STATS_FILE}" 2>/dev/null)
IFS='|' read -r nb_flux queue_events non_acquittes flux_coupes < <(jq -r '
    [ to_entries[] | select(.key | startswith("endpoint ")) | .value | select(type == "object") ]
    | [ length, ([.[].queued_events // 0] | add // 0), ([.[].unacknowledged_events // 0] | add // 0),
        ([ .[] | select(.state != "connected" and .state != "listening") | "\(.name // "?")(\(.state // "?"))" ] | join(" ")) ]
    | map(tostring) | join("|")' <<< "${statistiques}" 2>/dev/null)
if [[ "${nb_flux:-0}" -eq 0 ]]; then
    echo "UNKNOWN - Broker actif, aucune statistique de flux lue dans ${BROKER_STATS_FILE}"
    exit $UNKNOWN
fi

# Vérification des erreurs récentes dans les logs
nb_erreurs=0
if [[ -r "${BROKER_LOG}" ]]; then
    nb_erreurs=$(tail -200 "${BROKER_LOG}" 2>/dev/null | \
        grep -ciE "error|cannot|failed|disconnected" 2>/dev/null) || nb_erreurs=0
fi

perfdata="'queue_events'=${queue_events};${WARN};${CRIT};0; 'non_acquittes'=${non_acquittes};;;0 'erreurs_recentes'=${nb_erreurs}"

if (( queue_events >= CRIT )); then
    echo "CRITICAL - Broker actif mais file saturée : ${queue_events} événements en attente | ${perfdata}"
    exit $CRITICAL
elif (( queue_events >= WARN )); then
    echo "WARNING - Broker actif, file chargée : ${queue_events} événements en attente | ${perfdata}"
    exit $WARNING
elif [[ -n "${flux_coupes}" ]]; then
    echo "WARNING - Broker actif, flux non connecté(s) : ${flux_coupes} | ${perfdata}"
    exit $WARNING
fi

echo "OK - Broker Centreon actif (cbd), ${nb_flux} flux connectés, ${queue_events} événement(s) en file | ${perfdata}"
exit $OK
