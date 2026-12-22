#!/usr/bin/env bash
# =============================================================================
# NOM         : check_bdd_redis_memoire.sh
# DESCRIPTION : Surveille l'utilisation mémoire d'un serveur Redis
# USAGE       : check_bdd_redis_memoire.sh [-H <host>] [-p <port>] [-P <password>]
#                                           [-w <warn_mb|warn_pct>] [-c <crit_mb|crit_pct>]
#                                           [-t <timeout>]
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# Si maxmemory = 0 (illimité) : surveille used_memory en MB absolu
# Si maxmemory > 0            : surveille le ratio used_memory/maxmemory en %
# CRITICAL automatique si mem_fragmentation_ratio > 1.5 et plus de 100 Mo perdus
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification locale (maxmemory illimité, seuils en Mo) :
#   ./check_bdd_redis_memoire.sh -w 512 -c 1024
#
#   Avec hôte distant et mot de passe :
#   ./check_bdd_redis_memoire.sh -H 10.172.120.69 -P secret -w 512 -c 1024
#
#   Redis avec maxmemory configuré (seuils automatiquement en %) :
#   ./check_bdd_redis_memoire.sh -H 10.172.120.69 -w 80 -c 95
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_bdd_redis_memoire.sh -H $HOSTADDRESS$ -P $_SERVICEREDISPASS$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_bdd_redis_memoire]=/usr/lib/nagios/plugins/check_bdd_redis_memoire.sh -H $ARG1$ -P $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_bdd_redis_memoire -a $HOSTADDRESS$ $_SERVICEREDISPASS$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_bdd_redis_memoire : /usr/lib/nagios/plugins/check_bdd_redis_memoire.sh -H $ARG1$ -P $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   check_bdd_redis_memoire!$HOSTADDRESS$!$_SERVICEREDISPASS$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

HOST="127.0.0.1"
PORT=6379
REDIS_PASSWORD=""
WARN=512
CRIT=1024
TIMEOUT=10

FICHIER_CREDS="/etc/centreon/redis_credentials.conf"
if [[ -f "${FICHIER_CREDS}" && -r "${FICHIER_CREDS}" ]]; then
    source "${FICHIER_CREDS}" 2>/dev/null || true
fi

afficher_aide() {
    echo "Usage: $(basename "$0") [-H <host>] [-p <port>] [-P <password>] [-w <warn>] [-c <crit>] [-t <timeout>]"
    echo ""
    echo "Options :"
    echo "  -H <host>      Adresse du serveur Redis (défaut: 127.0.0.1)"
    echo "  -p <port>      Port Redis (défaut: 6379)"
    echo "  -P <password>  Mot de passe Redis (surcharge le fichier de configuration)"
    echo "  -w <val>       Seuil warning  : Mo si maxmemory=0, % si maxmemory>0 (défaut: 512)"
    echo "  -c <val>       Seuil critical : Mo si maxmemory=0, % si maxmemory>0 (défaut: 1024)"
    echo "  -t <timeout>   Délai d'expiration en secondes (défaut: 10)"
    echo "  -h             Afficher cette aide"
}

while getopts "H:p:P:w:c:t:h" opt; do
    case $opt in
        H) HOST="$OPTARG" ;;
        p) PORT="$OPTARG" ;;
        P) REDIS_PASSWORD="$OPTARG" ;;
        w) WARN="$OPTARG" ;;
        c) CRIT="$OPTARG" ;;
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

if ! grep -q '^used_memory:' <<< "${info_redis}"; then
    echo "UNKNOWN - Redis ${HOST}:${PORT} : réponse INFO inattendue ($(head -1 <<< "${info_redis}" | tr -d '\r' | cut -c1-80))"
    exit $UNKNOWN
fi

used_memory=$(echo "${info_redis}"       | grep '^used_memory:'              | tr -d '\r' | cut -d':' -f2)
used_memory_rss=$(echo "${info_redis}"   | grep '^used_memory_rss:'          | tr -d '\r' | cut -d':' -f2)
mem_fragmentation=$(echo "${info_redis}" | grep '^mem_fragmentation_ratio:'  | tr -d '\r' | cut -d':' -f2)
maxmemory=$(echo "${info_redis}"         | grep '^maxmemory:'                | tr -d '\r' | cut -d':' -f2)

used_memory=${used_memory:-0}
used_memory_rss=${used_memory_rss:-0}
mem_fragmentation=${mem_fragmentation:-1.0}
maxmemory=${maxmemory:-0}

used_memory_mb=$(awk "BEGIN { printf \"%d\", ${used_memory}     / 1024 / 1024 }")
rss_memory_mb=$(awk  "BEGIN { printf \"%d\", ${used_memory_rss} / 1024 / 1024 }")
# Sous 100 Mo perdus, le ratio ne dit rien : une instance presque vide affiche couramment
# 5 à 10 par le seul poids du processus (Redis applique ce plancher à sa défragmentation)
frag_critique=$(awk "BEGIN { print (${mem_fragmentation} > 1.5 && ${used_memory_rss} - ${used_memory} > 104857600) ? 1 : 0 }")

# Détermine le mode : ratio (maxmemory configuré) ou absolu (illimité)
if [[ "${maxmemory}" -gt 0 ]]; then
    maxmemory_mb=$(awk  "BEGIN { printf \"%d\", ${maxmemory} / 1024 / 1024 }")
    maxmemory_pct=$(awk "BEGIN { printf \"%d\", (${used_memory} / ${maxmemory}) * 100 }")
    mode="pct"
else
    maxmemory_mb=0
    maxmemory_pct=0
    mode="abs"
fi

perfdata="'used_memory_mb'=${used_memory_mb};${WARN};${CRIT} 'rss_memory_mb'=${rss_memory_mb} 'fragmentation_ratio'=${mem_fragmentation} 'maxmemory_pct'=${maxmemory_pct}%;${WARN};${CRIT}"

# Fragmentation > 1.5 = fuite mémoire probable → CRITICAL
if [[ "${frag_critique}" -eq 1 ]]; then
    echo "CRITICAL - Redis ${HOST}:${PORT} : fragmentation mémoire élevée (ratio=${mem_fragmentation} > 1.5) | ${perfdata}"
    exit $CRITICAL
fi

if [[ "${mode}" == "pct" ]]; then
    if [[ "${maxmemory_pct}" -ge "${CRIT}" ]]; then
        echo "CRITICAL - Redis ${HOST}:${PORT} : mémoire ${maxmemory_pct}% >= ${CRIT}% (${used_memory_mb}Mo/${maxmemory_mb}Mo) | ${perfdata}"
        exit $CRITICAL
    elif [[ "${maxmemory_pct}" -ge "${WARN}" ]]; then
        echo "WARNING - Redis ${HOST}:${PORT} : mémoire ${maxmemory_pct}% >= ${WARN}% (${used_memory_mb}Mo/${maxmemory_mb}Mo) | ${perfdata}"
        exit $WARNING
    else
        echo "OK - Redis ${HOST}:${PORT} : mémoire ${maxmemory_pct}% (${used_memory_mb}Mo/${maxmemory_mb}Mo), fragmentation=${mem_fragmentation} | ${perfdata}"
        exit $OK
    fi
else
    if [[ "${used_memory_mb}" -ge "${CRIT}" ]]; then
        echo "CRITICAL - Redis ${HOST}:${PORT} : mémoire ${used_memory_mb}Mo >= ${CRIT}Mo (maxmemory illimité) | ${perfdata}"
        exit $CRITICAL
    elif [[ "${used_memory_mb}" -ge "${WARN}" ]]; then
        echo "WARNING - Redis ${HOST}:${PORT} : mémoire ${used_memory_mb}Mo >= ${WARN}Mo (maxmemory illimité) | ${perfdata}"
        exit $WARNING
    else
        echo "OK - Redis ${HOST}:${PORT} : mémoire ${used_memory_mb}Mo (maxmemory illimité), fragmentation=${mem_fragmentation} | ${perfdata}"
        exit $OK
    fi
fi
