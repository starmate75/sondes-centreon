#!/usr/bin/env bash
# =============================================================================
# NOM         : check_rabbitmq.sh
# DESCRIPTION : Surveille RabbitMQ via son API REST (port 15672)
# USAGE       : check_rabbitmq.sh -H <host> [-p <port>] [-u <user>] [-P <password>]
#               [-q <queue>] [-w <warn_messages>] [-c <crit_messages>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# CONFIGURATION : Credentials optionnels via fichier
#
#   sudo bash -c 'cat > /etc/centreon/rabbitmq_credentials.conf << EOF
#   # Credentials RabbitMQ - créé le $(date +%Y-%m-%d)
#   RABBITMQ_USER="guest"
#   RABBITMQ_PASSWORD="guest"
#   EOF'
#   sudo chmod 640 /etc/centreon/rabbitmq_credentials.conf
#   sudo chown root:centreon /etc/centreon/rabbitmq_credentials.conf
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification globale avec credentials par défaut :
#   ./check_rabbitmq.sh -H 10.172.120.185
#
#   Surveillance d'une queue spécifique :
#   ./check_rabbitmq.sh -H 10.172.120.185 -q ma_queue -w 500 -c 5000
#
#   Avec authentification explicite :
#   ./check_rabbitmq.sh -H 10.172.120.185 -u admin -P secret -w 1000 -c 10000
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_rabbitmq.sh -H $HOSTADDRESS$ -q $_SERVICEQUEUE$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_rabbitmq]=/usr/lib/nagios/plugins/check_rabbitmq.sh -H $ARG1$ -q $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_rabbitmq -a $HOSTADDRESS$ $_SERVICEQUEUE$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_rabbitmq : /usr/lib/nagios/plugins/check_rabbitmq.sh -H $ARG1$ -q $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   check_rabbitmq!$HOSTADDRESS$!$_SERVICEQUEUE$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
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
readonly CREDENTIALS_FILE="/etc/centreon/rabbitmq_credentials.conf"

# Valeurs par défaut
WARN=1000
CRIT=10000
TIMEOUT=10
HOST="localhost"
PORT=15672
USER="guest"
PASSWORD="guest"
QUEUE=""

usage() {
    echo "Usage: ${PROGNAME} -H <host> [-p <port>] [-u <user>] [-P <password>]"
    echo "       [-q <queue>] [-w <warn_messages>] [-c <crit_messages>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -H  Hôte RabbitMQ (défaut: localhost)"
    echo "  -p  Port API REST (défaut: ${PORT})"
    echo "  -u  Utilisateur (défaut: guest)"
    echo "  -P  Mot de passe (défaut: guest)"
    echo "  -q  Nom de la queue à surveiller (optionnel, surveille toutes si absent)"
    echo "  -w  Seuil WARNING messages en attente (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL messages en attente (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Chargement credentials si fichier présent
if [[ -r "${CREDENTIALS_FILE}" ]]; then
    source "${CREDENTIALS_FILE}"
    USER="${RABBITMQ_USER:-guest}"
    PASSWORD="${RABBITMQ_PASSWORD:-guest}"
fi

while getopts "H:p:u:P:q:w:c:t:h" opt; do
    case "${opt}" in
        H) HOST="${OPTARG}" ;;
        p) PORT="${OPTARG}" ;;
        u) USER="${OPTARG}" ;;
        P) PASSWORD="${OPTARG}" ;;
        q) QUEUE="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if ! command -v curl &>/dev/null; then
    echo "UNKNOWN - Commande 'curl' introuvable"
    exit $UNKNOWN
fi

if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - Commande 'jq' introuvable"
    exit $UNKNOWN
fi

BASE_URL="http://${HOST}:${PORT}/api"

# Vérification de l'aperçu global
overview=$(timeout "${TIMEOUT}" curl -s -u "${USER}:${PASSWORD}" \
    "${BASE_URL}/overview" 2>/dev/null) || {
    echo "CRITICAL - Impossible de joindre l'API RabbitMQ (${HOST}:${PORT})"
    exit $CRITICAL
}

if ! echo "${overview}" | jq . &>/dev/null; then
    echo "CRITICAL - Réponse API RabbitMQ invalide (authentification échouée ?)"
    exit $CRITICAL
fi

# Alarmes mémoire et disque (prioritaires)
memory_alarm=$(echo "${overview}" | jq -r '.object_totals // {} | .object_totals' 2>/dev/null) || memory_alarm=""
mem_node_alarm=$(timeout "${TIMEOUT}" curl -s -u "${USER}:${PASSWORD}" \
    "${BASE_URL}/nodes" 2>/dev/null | jq -r '[.[] | .mem_alarm] | any' 2>/dev/null) || mem_node_alarm="false"
disk_node_alarm=$(timeout "${TIMEOUT}" curl -s -u "${USER}:${PASSWORD}" \
    "${BASE_URL}/nodes" 2>/dev/null | jq -r '[.[] | .disk_free_alarm] | any' 2>/dev/null) || disk_node_alarm="false"

# Mémoire totale nœud principal
memory_mb=$(timeout "${TIMEOUT}" curl -s -u "${USER}:${PASSWORD}" \
    "${BASE_URL}/nodes" 2>/dev/null | jq -r '[.[].mem_used] | add // 0' 2>/dev/null) || memory_mb=0
memory_mb=$(( memory_mb / 1024 / 1024 ))

if [[ "${mem_node_alarm}" == "true" ]]; then
    echo "CRITICAL - Alarme mémoire RabbitMQ active ! Mémoire: ${memory_mb}MB | 'messages_queue'=0;${WARN};${CRIT} 'consumers'=0 'memory_mb'=${memory_mb}"
    exit $CRITICAL
fi

if [[ "${disk_node_alarm}" == "true" ]]; then
    echo "CRITICAL - Alarme disque RabbitMQ active ! Espace disque insuffisant | 'messages_queue'=0;${WARN};${CRIT} 'consumers'=0 'memory_mb'=${memory_mb}"
    exit $CRITICAL
fi

# Surveillance d'une queue spécifique
if [[ -n "${QUEUE}" ]]; then
    # Encode l'URL du vhost par défaut
    queue_data=$(timeout "${TIMEOUT}" curl -s -u "${USER}:${PASSWORD}" \
        "${BASE_URL}/queues/%2F/${QUEUE}" 2>/dev/null) || {
        echo "CRITICAL - Impossible de récupérer les données de la queue '${QUEUE}'"
        exit $CRITICAL
    }

    if echo "${queue_data}" | grep -q '"error"'; then
        echo "CRITICAL - Queue '${QUEUE}' introuvable sur ${HOST}"
        exit $CRITICAL
    fi

    messages=$(echo "${queue_data}" | jq -r '.messages // 0')
    consumers=$(echo "${queue_data}" | jq -r '.consumers // 0')
    perfdata="'messages_queue'=${messages};${WARN};${CRIT};0; 'consumers'=${consumers} 'memory_mb'=${memory_mb}"

    if (( messages >= CRIT )); then
        echo "CRITICAL - Queue '${QUEUE}': ${messages} messages en attente, ${consumers} consommateurs | ${perfdata}"
        exit $CRITICAL
    elif (( messages >= WARN )); then
        echo "WARNING - Queue '${QUEUE}': ${messages} messages en attente, ${consumers} consommateurs | ${perfdata}"
        exit $WARNING
    else
        echo "OK - Queue '${QUEUE}': ${messages} messages, ${consumers} consommateurs | ${perfdata}"
        exit $OK
    fi
fi

# Surveillance globale (toutes les queues)
queues_data=$(timeout "${TIMEOUT}" curl -s -u "${USER}:${PASSWORD}" \
    "${BASE_URL}/queues" 2>/dev/null) || {
    echo "CRITICAL - Impossible de lister les queues RabbitMQ"
    exit $CRITICAL
}

total_messages=$(echo "${queues_data}" | jq -r '[.[].messages // 0] | add // 0')
total_consumers=$(echo "${queues_data}" | jq -r '[.[].consumers // 0] | add // 0')
nb_queues=$(echo "${queues_data}" | jq -r 'length // 0')

perfdata="'messages_queue'=${total_messages};${WARN};${CRIT};0; 'consumers'=${total_consumers} 'memory_mb'=${memory_mb}"

if (( total_messages >= CRIT )); then
    echo "CRITICAL - ${total_messages} messages en attente sur ${nb_queues} queues, ${total_consumers} consommateurs | ${perfdata}"
    exit $CRITICAL
elif (( total_messages >= WARN )); then
    echo "WARNING - ${total_messages} messages en attente sur ${nb_queues} queues | ${perfdata}"
    exit $WARNING
else
    echo "OK - ${nb_queues} queues, ${total_messages} messages, ${total_consumers} consommateurs, Mémoire: ${memory_mb}MB | ${perfdata}"
    exit $OK
fi
