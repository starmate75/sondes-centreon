#!/usr/bin/env bash
# =============================================================================
# NOM         : check_bdd_redis_clients.sh
# DESCRIPTION : Surveille les connexions clients et le hit ratio d'un serveur Redis
# USAGE       : check_bdd_redis_clients.sh [-H <host>] [-p <port>] [-P <password>]
#                                           [-w <warn_clients>] [-c <crit_clients>]
#                                           [-W <warn_hitratio%>] [-C <crit_hitratio%>]
#                                           [-t <timeout>]
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# Métriques surveillées :
#   connected_clients, blocked_clients, keyspace_hits, keyspace_misses, hit_ratio
# Le hit ratio est inversé : WARNING si EN DESSOUS du seuil -W (cache peu efficace)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification locale avec seuils par défaut :
#   ./check_bdd_redis_clients.sh
#
#   Avec hôte distant, mot de passe et seuils personnalisés :
#   ./check_bdd_redis_clients.sh -H 10.172.120.69 -P secret -w 200 -c 1000 -W 90 -C 70
#
#   Avec timeout réduit :
#   ./check_bdd_redis_clients.sh -H 10.172.120.69 -t 5
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_bdd_redis_clients.sh -H $HOSTADDRESS$ -P $_SERVICEREDISPASS$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_bdd_redis_clients]=/usr/lib/nagios/plugins/check_bdd_redis_clients.sh -H $ARG1$ -P $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_bdd_redis_clients -a $HOSTADDRESS$ $_SERVICEREDISPASS$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_bdd_redis_clients : /usr/lib/nagios/plugins/check_bdd_redis_clients.sh -H $ARG1$ -P $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   check_bdd_redis_clients!$HOSTADDRESS$!$_SERVICEREDISPASS$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

HOST="127.0.0.1"
PORT=6379
REDIS_PASSWORD=""
WARN=100       # Seuil warning clients connectés
CRIT=500       # Seuil critical clients connectés
W_HITRATIO=80  # Seuil warning hit ratio % (alerte si EN DESSOUS)
C_HITRATIO=60  # Seuil critical hit ratio % (alerte si EN DESSOUS)
TIMEOUT=10

FICHIER_CREDS="/etc/centreon/redis_credentials.conf"
if [[ -f "${FICHIER_CREDS}" && -r "${FICHIER_CREDS}" ]]; then
    source "${FICHIER_CREDS}" 2>/dev/null || true
fi

afficher_aide() {
    echo "Usage: $(basename "$0") [-H <host>] [-p <port>] [-P <password>]"
    echo "                         [-w <warn_clients>] [-c <crit_clients>]"
    echo "                         [-W <warn_hitratio%>] [-C <crit_hitratio%>]"
    echo "                         [-t <timeout>]"
    echo ""
    echo "Options :"
    echo "  -H <host>          Adresse du serveur Redis (défaut: 127.0.0.1)"
    echo "  -p <port>          Port Redis (défaut: 6379)"
    echo "  -P <password>      Mot de passe Redis (surcharge le fichier de configuration)"
    echo "  -w <clients>       Seuil warning  clients connectés (défaut: 100)"
    echo "  -c <clients>       Seuil critical clients connectés (défaut: 500)"
    echo "  -W <pct>           Seuil warning  hit ratio % — alerte si EN DESSOUS (défaut: 80)"
    echo "  -C <pct>           Seuil critical hit ratio % — alerte si EN DESSOUS (défaut: 60)"
    echo "  -t <timeout>       Délai d'expiration en secondes (défaut: 10)"
    echo "  -h                 Afficher cette aide"
}

while getopts "H:p:P:w:c:W:C:t:h" opt; do
    case $opt in
        H) HOST="$OPTARG" ;;
        p) PORT="$OPTARG" ;;
        P) REDIS_PASSWORD="$OPTARG" ;;
        w) WARN="$OPTARG" ;;
        c) CRIT="$OPTARG" ;;
        W) W_HITRATIO="$OPTARG" ;;
        C) C_HITRATIO="$OPTARG" ;;
        t) TIMEOUT="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide : -$OPTARG"; exit $UNKNOWN ;;
    esac
done

if ! command -v redis-cli &>/dev/null; then
    echo "UNKNOWN - redis-cli n'est pas installé ou non disponible dans le PATH"
    exit $UNKNOWN
fi

# Par l'environnement : en argument, le mot de passe se lirait dans la liste des processus
[[ -n "${REDIS_PASSWORD}" ]] && export REDISCLI_AUTH="${REDIS_PASSWORD}"

info_redis=$(timeout "${TIMEOUT}" redis-cli -h "${HOST}" -p "${PORT}" INFO 2>/dev/null) || true

if [[ -z "${info_redis}" ]]; then
    echo "CRITICAL - Impossible de se connecter à Redis ${HOST}:${PORT}"
    exit $CRITICAL
fi

if echo "${info_redis}" | grep -qi "NOAUTH\|WRONGPASS\|ERR.*auth"; then
    echo "CRITICAL - Échec d'authentification Redis ${HOST}:${PORT}"
    exit $CRITICAL
fi

if ! grep -q '^connected_clients:' <<< "${info_redis}"; then
    echo "UNKNOWN - Redis ${HOST}:${PORT} : réponse INFO inattendue ($(head -1 <<< "${info_redis}" | tr -d '\r' | cut -c1-80))"
    exit $UNKNOWN
fi

connected_clients=$(echo "${info_redis}" | grep '^connected_clients:'  | tr -d '\r' | cut -d':' -f2)
blocked_clients=$(echo "${info_redis}"   | grep '^blocked_clients:'    | tr -d '\r' | cut -d':' -f2)
keyspace_hits=$(echo "${info_redis}"     | grep '^keyspace_hits:'      | tr -d '\r' | cut -d':' -f2)
keyspace_misses=$(echo "${info_redis}"   | grep '^keyspace_misses:'    | tr -d '\r' | cut -d':' -f2)

connected_clients=${connected_clients:-0}
blocked_clients=${blocked_clients:-0}
keyspace_hits=${keyspace_hits:-0}
keyspace_misses=${keyspace_misses:-0}

# Calcul du hit ratio
total_ops=$(( keyspace_hits + keyspace_misses ))
if [[ "${total_ops}" -gt 0 ]]; then
    hit_ratio=$(awk "BEGIN { printf \"%d\", (${keyspace_hits} / ${total_ops}) * 100 }")
else
    hit_ratio=100  # Pas encore de requêtes : considéré OK
fi

perfdata="'clients'=${connected_clients};${WARN};${CRIT} 'blocked'=${blocked_clients} 'hit_ratio'=${hit_ratio}%;${W_HITRATIO};${C_HITRATIO} 'hits'=${keyspace_hits} 'misses'=${keyspace_misses}"

# Évaluation CRITICAL : clients ou hit ratio trop bas
if [[ "${connected_clients}" -ge "${CRIT}" ]]; then
    echo "CRITICAL - Redis ${HOST}:${PORT} : ${connected_clients} clients >= ${CRIT} (bloqués: ${blocked_clients}, hit_ratio: ${hit_ratio}%) | ${perfdata}"
    exit $CRITICAL
fi

if [[ "${hit_ratio}" -lt "${C_HITRATIO}" && "${total_ops}" -gt 0 ]]; then
    echo "CRITICAL - Redis ${HOST}:${PORT} : hit ratio ${hit_ratio}% < ${C_HITRATIO}% (cache inefficace, clients: ${connected_clients}) | ${perfdata}"
    exit $CRITICAL
fi

# Évaluation WARNING : clients ou hit ratio trop bas
if [[ "${connected_clients}" -ge "${WARN}" ]]; then
    echo "WARNING - Redis ${HOST}:${PORT} : ${connected_clients} clients >= ${WARN} (bloqués: ${blocked_clients}, hit_ratio: ${hit_ratio}%) | ${perfdata}"
    exit $WARNING
fi

if [[ "${hit_ratio}" -lt "${W_HITRATIO}" && "${total_ops}" -gt 0 ]]; then
    echo "WARNING - Redis ${HOST}:${PORT} : hit ratio ${hit_ratio}% < ${W_HITRATIO}% (cache peu efficace, clients: ${connected_clients}) | ${perfdata}"
    exit $WARNING
fi

echo "OK - Redis ${HOST}:${PORT} : clients=${connected_clients} (bloqués: ${blocked_clients}), hit_ratio=${hit_ratio}% | ${perfdata}"
exit $OK
