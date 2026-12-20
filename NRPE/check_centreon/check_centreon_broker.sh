#!/usr/bin/env bash
# =============================================================================
# NOM         : check_centreon_broker.sh
# DESCRIPTION : Vérifie l'état du Centreon Broker (cbd) et sa file d'événements
# USAGE       : check_centreon_broker.sh [-w <warn_queue>] [-c <crit_queue>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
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
#   $USER1$/check_centreon_broker.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_centreon_broker]=/usr/lib/nagios/plugins/check_centreon_broker.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_centreon_broker -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_centreon_broker : /usr/lib/nagios/plugins/check_centreon_broker.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_centreon_broker!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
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
readonly BROKER_STATS_FILE="/var/lib/centreon-broker/central-broker-master.json"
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
    echo "CRITICAL - Service cbd arrêté (statut: ${statut_cbd}) | 'queue_events'=0;${WARN};${CRIT} 'latency_ms'=0"
    exit $CRITICAL
fi

queue_events=0
latency_ms=0

# Lecture des stats broker si le fichier JSON existe
if [[ -r "${BROKER_STATS_FILE}" ]] && command -v jq &>/dev/null; then
    # Tentative de lecture de la file d'événements et de la latence
    queue_events=$(jq -r '.[] | select(.event_queue_max_size // empty) | .event_queue_max_size // 0' \
        "${BROKER_STATS_FILE}" 2>/dev/null | head -1) || queue_events=0
    queue_events=${queue_events:-0}

    latency_ms=$(jq -r '.[] | select(.average_latency // empty) | .average_latency // 0' \
        "${BROKER_STATS_FILE}" 2>/dev/null | head -1) || latency_ms=0
    latency_ms=${latency_ms:-0}
fi

# Vérification des erreurs récentes dans les logs
nb_erreurs=0
if [[ -r "${BROKER_LOG}" ]]; then
    nb_erreurs=$(tail -200 "${BROKER_LOG}" 2>/dev/null | \
        grep -ciE "error|cannot|failed|disconnected" 2>/dev/null) || nb_erreurs=0
fi

perfdata="'queue_events'=${queue_events};${WARN};${CRIT};0; 'latency_ms'=${latency_ms} 'erreurs_recentes'=${nb_erreurs}"

if (( queue_events >= CRIT )); then
    echo "CRITICAL - Broker actif mais file saturée : ${queue_events} événements en attente | ${perfdata}"
    exit $CRITICAL
elif (( queue_events >= WARN )); then
    echo "WARNING - Broker actif, file chargée : ${queue_events} événements en attente | ${perfdata}"
    exit $WARNING
fi

echo "OK - Broker Centreon actif (cbd), file: ${queue_events} événements, latence: ${latency_ms}ms | ${perfdata}"
exit $OK
