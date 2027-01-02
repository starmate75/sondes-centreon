#!/usr/bin/env bash
# =============================================================================
# NOM         : check_rabbitmq.sh
# DESCRIPTION : Surveille RabbitMQ via son API REST (port 15672)
# USAGE       : check_rabbitmq.sh -H <host> [-p <port>] [-u <user>] [-P <password>]
#               [-q <queue>] [-w <warn_messages>] [-c <crit_messages>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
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
#   ./check_rabbitmq.sh -H 192.0.2.185
#
#   Surveillance d'une queue spécifique :
#   ./check_rabbitmq.sh -H 192.0.2.185 -q ma_queue -w 500 -c 5000
#
#   Avec authentification explicite :
#   ./check_rabbitmq.sh -H 192.0.2.185 -u admin -P secret -w 1000 -c 10000
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_rabbitmq.sh -H $HOSTADDRESS$ -q $_SERVICEQUEUE$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_rabbitmq]=/usr/lib/nagios/plugins/check_rabbitmq.sh -H $ARG1$ -q $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_rabbitmq -a $HOSTADDRESS$ $_SERVICEQUEUE$ $_SERVICEWARNING$ $_SERVICECRITICAL$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_rabbitmq : /usr/lib/nagios/plugins/check_rabbitmq.sh -H $ARG1$ -q $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   check_rabbitmq!$HOSTADDRESS$!$_SERVICEQUEUE$!$_SERVICEWARNING$!$_SERVICECRITICAL$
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

# Appelle une ressource de l'API et range le JSON dans la variable nommée $2.
# Un refus (401) est aussi du JSON : seul le code HTTP dit si la réponse compte
appeler_api() {
    local reponse code
    reponse=$(printf 'user = "%s:%s"\n' "${USER//\"/\\\"}" "${PASSWORD//\"/\\\"}" \
        | curl -s --max-time "${TIMEOUT}" --config - -w '\n%{http_code}' "${BASE_URL}$1" 2>/dev/null)
    code=$(tail -1 <<< "${reponse}")
    reponse=$(sed '$d' <<< "${reponse}")
    case "${code}" in
        200) ;;
        000|"") echo "CRITICAL - Impossible de joindre l'API RabbitMQ (${HOST}:${PORT})"; exit $CRITICAL ;;
        401|403) echo "UNKNOWN - API RabbitMQ (${HOST}:${PORT}) : accès refusé (HTTP ${code}), identifiants ou droits « monitoring » à vérifier"; exit $UNKNOWN ;;
        404) echo "CRITICAL - Introuvable sur ${HOST} : $1"; exit $CRITICAL ;;
        *) echo "CRITICAL - API RabbitMQ (${HOST}:${PORT}) : HTTP ${code} sur $1"; exit $CRITICAL ;;
    esac
    if ! jq -e "$3" <<< "${reponse}" &>/dev/null; then
        echo "UNKNOWN - Réponse inattendue de l'API RabbitMQ (${HOST}:${PORT}) sur $1"
        exit $UNKNOWN
    fi
    printf -v "$2" '%s' "${reponse}"
}

# Alarmes mémoire et disque (prioritaires)
appeler_api "/nodes" noeuds 'type == "array" and length > 0'
mem_node_alarm=$(jq -r 'any(.[]; .mem_alarm == true)' <<< "${noeuds}")
disk_node_alarm=$(jq -r 'any(.[]; .disk_free_alarm == true)' <<< "${noeuds}")
memory_mb=$(jq -r '([.[].mem_used // 0] | add) / 1048576 | floor' <<< "${noeuds}")
noeuds_arretes=$(jq -r '[.[] | select(.running == false) | .name] | join(", ")' <<< "${noeuds}")

if [[ -n "${noeuds_arretes}" ]]; then
    echo "CRITICAL - Nœud(s) RabbitMQ arrêté(s) : ${noeuds_arretes} | 'memory_mb'=${memory_mb}"
    exit $CRITICAL
fi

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
    # « / », le vhost par défaut, s'écrit %2F dans l'URL
    appeler_api "/queues/%2F/$(jq -rn --arg q "${QUEUE}" '$q | @uri')" queue_data 'has("name")'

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
appeler_api "/queues" queues_data 'type == "array"'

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
