#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mysql.sh
# Description : Vérifie la disponibilité et le temps de réponse de MySQL
# Date        : 2026-12-22
# Version     : 2.3
# Usage       : ./check_bdd_mysql.sh -H <host> -p <port> -u <user> -P <pass>
#               [-t <timeout>] [-w <warn>] [-c <crit>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification basique :
#   ./check_bdd_mysql.sh -H 10.172.120.247 -p 3306 -u nagios -P secret
#
#   Avec seuils de temps de réponse :
#   ./check_bdd_mysql.sh -H 10.172.120.247 -p 3306 -u nagios -P secret -w 1 -c 3 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_bdd_mysql.sh -H $HOSTADDRESS$ -p $_SERVICEPORT$$ -u $_SERVICEDBUSER$$ -P $_SERVICEDBPASS$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_bdd_mysql]=/usr/lib/nagios/plugins/check_bdd_mysql.sh -H $ARG1$ -p $ARG2$ -u $ARG3$ -P $ARG4$ -w $ARG5$ -c $ARG6$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_bdd_mysql -a $HOSTADDRESS$ $_SERVICEPORT$$ $_SERVICEDBUSER$$ $_SERVICEDBPASS$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_bdd_mysql : /usr/lib/nagios/plugins/check_bdd_mysql.sh -H $ARG1$ -p $ARG2$ -u $ARG3$ -P $ARG4$ -w $ARG5$ -c $ARG6$
#   Commande Centreon :
#   check_bdd_mysql!$HOSTADDRESS$!$_SERVICEPORT$$!$_SERVICEDBUSER$$!$_SERVICEDBPASS$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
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
    echo "Usage : $(basename "$0") -H <host> -p <port> -u <user> -P <pass> [-t <timeout>] [-w <warn>] [-c <crit>]"
    echo ""
    echo "  -H  Hôte MySQL (obligatoire)"
    echo "  -p  Port MySQL (obligatoire, défaut usuel: 3306)"
    echo "  -u  Utilisateur MySQL (obligatoire)"
    echo "  -P  Mot de passe MySQL (obligatoire)"
    echo "  -t  Timeout de connexion en secondes (défaut: 10)"
    echo "  -w  Seuil WARNING en secondes (défaut: 2)"
    echo "  -c  Seuil CRITICAL en secondes (défaut: 5)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.247 -p 3306 -u nagios -P secret"
    echo "  $(basename "$0") -H mysql.exemple.com -p 3306 -u nagios -P secret -w 1 -c 3 -t 15"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Connexion réussie dans les seuils"
    echo "  1 = WARNING  Temps de réponse élevé"
    echo "  2 = CRITICAL Connexion refusée ou temps de réponse dépassant le seuil critique"
    echo "  3 = UNKNOWN  Client mysql absent ou erreur inattendue"
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
db_host=""
db_port=""
db_user=""
db_pass=""
db_timeout=10
warn_time=2
crit_time=5

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:p:u:P:t:w:c:h" opt; do
    case $opt in
        H) db_host="$OPTARG" ;;
        p) db_port="$OPTARG" ;;
        u) db_user="$OPTARG" ;;
        P) db_pass="$OPTARG" ;;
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

# ── Vérification que mysql est disponible ─────────────────────────────────
client=""
for candidat in mariadb mysql; do
    command -v "$candidat" > /dev/null 2>&1 && { client=$candidat; break; }
done
if [[ -z "$client" ]]; then
    echo "UNKNOWN - Client mysql non installé sur ce système"
    exit $UNKNOWN
fi

# ── Mesure du temps de réponse avec timeout configurable ──────────────────
START=$(date +%s%N)
# Par l'environnement : en argument, le mot de passe se lirait dans la liste des processus
cmd_stderr=$(MYSQL_PWD="$db_pass" timeout "$db_timeout" "$client" \
    -h "$db_host" -P "$db_port" -u "$db_user" \
    --connect-timeout="$db_timeout" -e "SELECT 1;" 2>&1 >/dev/null)
MYSQL_EXIT=$?
END=$(date +%s%N)

RESPONSE_TIME=$(LC_ALL=C awk -v d="$((END - START))" 'BEGIN { printf "%.3f", d / 1e9 }')
PERFDATA="'response_time'=${RESPONSE_TIME}s;${warn_time};${crit_time};0"

# ── Analyse du résultat ────────────────────────────────────────────────────
if [[ $MYSQL_EXIT -eq 124 ]]; then
    echo "CRITICAL - Timeout connexion MySQL (${db_timeout}s dépassé) sur $db_host:$db_port | $PERFDATA"
    exit $CRITICAL
elif [[ $MYSQL_EXIT -ne 0 ]]; then
    if echo "$cmd_stderr" | grep -qi "connection refused\|Can't connect\|refused"; then
        echo "CRITICAL - Connexion refusée par MySQL sur $db_host:$db_port | $PERFDATA"
        exit $CRITICAL
    else
        echo "UNKNOWN - Erreur lors de la connexion à MySQL sur $db_host:$db_port | $PERFDATA"
        exit $UNKNOWN
    fi
fi

if LC_ALL=C awk -v a="$RESPONSE_TIME" -v b="$crit_time" 'BEGIN { exit !(a + 0 > b + 0) }'; then
    echo "CRITICAL - MySQL répond mais trop lentement: ${RESPONSE_TIME}s | $PERFDATA"
    exit $CRITICAL
elif LC_ALL=C awk -v a="$RESPONSE_TIME" -v b="$warn_time" 'BEGIN { exit !(a + 0 > b + 0) }'; then
    echo "WARNING - MySQL répond lentement: ${RESPONSE_TIME}s | $PERFDATA"
    exit $WARNING
else
    echo "OK - MySQL accessible, temps de réponse: ${RESPONSE_TIME}s | $PERFDATA"
    exit $OK
fi
