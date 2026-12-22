#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_postgres.sh
# Description : Vérifie la disponibilité et le temps de réponse de PostgreSQL (connexion directe)
# Date        : 2026-12-22
# Version     : 2.2
# Usage       : ./check_bdd_postgres.sh -H <host> -p <port> -u <user> -P <pass> -d <db>
#               [-t <timeout>] [-w <warn>] [-c <crit>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification basique :
#   ./check_bdd_postgres.sh -H 10.172.120.38 -p 5432 -u nagios -P secret -d postgres
#
#   Avec seuils de temps de réponse :
#   ./check_bdd_postgres.sh -H 10.172.120.38 -p 5432 -u nagios -P secret -d mydb -w 1 -c 3 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_bdd_postgres.sh -H $HOSTADDRESS$ -p $_SERVICEPORT$$ -u $_SERVICEDBUSER$$ -P $_SERVICEDBPASS$$ -d $_SERVICEDBNAME$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_bdd_postgres]=/usr/lib/nagios/plugins/check_bdd_postgres.sh -H $ARG1$ -p $ARG2$ -u $ARG3$ -P $ARG4$ -d $ARG5$ -w $ARG6$ -c $ARG7$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_bdd_postgres -a $HOSTADDRESS$ $_SERVICEPORT$$ $_SERVICEDBUSER$$ $_SERVICEDBPASS$$ $_SERVICEDBNAME$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_bdd_postgres : /usr/lib/nagios/plugins/check_bdd_postgres.sh -H $ARG1$ -p $ARG2$ -u $ARG3$ -P $ARG4$ -d $ARG5$ -w $ARG6$ -c $ARG7$
#   Commande Centreon :
#   check_bdd_postgres!$HOSTADDRESS$!$_SERVICEPORT$$!$_SERVICEDBUSER$$!$_SERVICEDBPASS$$!$_SERVICEDBNAME$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# ── Fonctions ──────────────────────────────────────────────────────────────


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
afficher_aide() {
    echo "Usage : $(basename "$0") -H <host> -p <port> -u <user> -P <pass> -d <db> [-t <timeout>] [-w <warn>] [-c <crit>]"
    echo ""
    echo "  -H  Hôte PostgreSQL (obligatoire)"
    echo "  -p  Port PostgreSQL (obligatoire, défaut usuel: 5432)"
    echo "  -u  Utilisateur PostgreSQL (obligatoire)"
    echo "  -P  Mot de passe PostgreSQL (obligatoire)"
    echo "  -d  Nom de la base de données (obligatoire)"
    echo "  -t  Timeout de connexion en secondes (défaut: 10)"
    echo "  -w  Seuil WARNING en secondes (défaut: 2)"
    echo "  -c  Seuil CRITICAL en secondes (défaut: 5)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.38 -p 5432 -u nagios -P secret -d postgres"
    echo "  $(basename "$0") -H pg.exemple.com -p 5432 -u nagios -P secret -d mydb -w 1 -c 3 -t 15"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Connexion réussie dans les seuils"
    echo "  1 = WARNING  Temps de réponse élevé"
    echo "  2 = CRITICAL Connexion refusée ou temps de réponse dépassant le seuil critique"
    echo "  3 = UNKNOWN  Client psql absent, timeout dépassé, ou erreur inattendue"
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
db_host=""
db_port=""
db_user=""
db_pass=""
db_name=""
db_timeout=10
warn_time=2
crit_time=5

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:p:u:P:d:t:w:c:h" opt; do
    case $opt in
        H) db_host="$OPTARG" ;;
        p) db_port="$OPTARG" ;;
        u) db_user="$OPTARG" ;;
        P) db_pass="$OPTARG" ;;
        d) db_name="$OPTARG" ;;
        t) db_timeout="$OPTARG" ;;
        w) warn_time="$OPTARG" ;;
        c) crit_time="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${db_host:-}" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }
[[ -z "${db_port:-}" ]] && { echo "UNKNOWN - Port manquant (-p)"; exit $UNKNOWN; }
[[ -z "${db_user:-}" ]] && { echo "UNKNOWN - Utilisateur manquant (-u)"; exit $UNKNOWN; }
[[ -z "${db_pass:-}" ]] && { echo "UNKNOWN - Mot de passe manquant (-P)"; exit $UNKNOWN; }
[[ -z "${db_name:-}" ]] && { echo "UNKNOWN - Base de données manquante (-d)"; exit $UNKNOWN; }

# ── Vérification que psql est disponible ──────────────────────────────────
if ! command -v psql > /dev/null 2>&1; then
    echo "UNKNOWN - Client psql non installé sur ce système"
    exit $UNKNOWN
fi

# ── Mesure du temps de réponse avec timeout configurable ──────────────────
START=$(date +%s%N)
cmd_stderr=$(PGPASSWORD="$db_pass" PGCONNECT_TIMEOUT="$db_timeout" \
    timeout "$db_timeout" psql \
    -h "$db_host" -p "$db_port" -U "$db_user" -d "$db_name" \
    -c "SELECT 1;" 2>&1 >/dev/null)
PSQL_EXIT=$?
END=$(date +%s%N)

RESPONSE_TIME=$(LC_ALL=C awk -v d="$((END - START))" 'BEGIN { printf "%.3f", d / 1e9 }')
PERFDATA="'response_time'=${RESPONSE_TIME}s;${warn_time};${crit_time};0"

# ── Analyse du résultat ────────────────────────────────────────────────────
if [[ $PSQL_EXIT -eq 124 ]]; then
    echo "UNKNOWN - Timeout connexion PostgreSQL (${db_timeout}s dépassé) sur $db_host:$db_port | $PERFDATA"
    exit $UNKNOWN
elif [[ $PSQL_EXIT -ne 0 ]]; then
    if echo "$cmd_stderr" | grep -qi "connection refused\|could not connect\|refused"; then
        echo "CRITICAL - Connexion refusée par PostgreSQL sur $db_host:$db_port | $PERFDATA"
        exit $CRITICAL
    else
        echo "UNKNOWN - Erreur lors de la connexion à PostgreSQL sur $db_host:$db_port | $PERFDATA"
        exit $UNKNOWN
    fi
fi

if LC_ALL=C awk -v a="$RESPONSE_TIME" -v b="$crit_time" 'BEGIN { exit !(a + 0 > b + 0) }'; then
    echo "CRITICAL - PostgreSQL répond mais trop lentement: ${RESPONSE_TIME}s | $PERFDATA"
    exit $CRITICAL
elif LC_ALL=C awk -v a="$RESPONSE_TIME" -v b="$warn_time" 'BEGIN { exit !(a + 0 > b + 0) }'; then
    echo "WARNING - PostgreSQL répond lentement: ${RESPONSE_TIME}s | $PERFDATA"
    exit $WARNING
else
    echo "OK - PostgreSQL accessible, temps de réponse: ${RESPONSE_TIME}s | $PERFDATA"
    exit $OK
fi
