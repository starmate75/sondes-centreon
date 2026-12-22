#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mongodb.sh
# Description : Vérifie la disponibilité et le temps de réponse de MongoDB
# Date        : 2026-12-22
# Version     : 2.2
# Usage       : ./check_bdd_mongodb.sh -H <host> -p <port> -u <user> -P <pass>
#               [-t <timeout>] [-w <warn>] [-c <crit>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification basique :
#   ./check_bdd_mongodb.sh -H 10.172.120.185 -p 27017 -u admin -P secret
#
#   Avec seuils de temps de réponse :
#   ./check_bdd_mongodb.sh -H 10.172.120.185 -p 27017 -u admin -P secret -w 1 -c 3 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_bdd_mongodb.sh -H $HOSTADDRESS$ -p $_SERVICEPORT$$ -u $_SERVICEDBUSER$$ -P $_SERVICEDBPASS$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_bdd_mongodb]=/usr/lib/nagios/plugins/check_bdd_mongodb.sh -H $ARG1$ -p $ARG2$ -u $ARG3$ -P $ARG4$ -w $ARG5$ -c $ARG6$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_bdd_mongodb -a $HOSTADDRESS$ $_SERVICEPORT$$ $_SERVICEDBUSER$$ $_SERVICEDBPASS$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_bdd_mongodb : /usr/lib/nagios/plugins/check_bdd_mongodb.sh -H $ARG1$ -p $ARG2$ -u $ARG3$ -P $ARG4$ -w $ARG5$ -c $ARG6$
#   Commande Centreon :
#   check_bdd_mongodb!$HOSTADDRESS$!$_SERVICEPORT$$!$_SERVICEDBUSER$$!$_SERVICEDBPASS$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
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
    echo "  -H  Hôte MongoDB (obligatoire)"
    echo "  -p  Port MongoDB (obligatoire)"
    echo "  -u  Utilisateur MongoDB (obligatoire)"
    echo "  -P  Mot de passe MongoDB (obligatoire)"
    echo "  -t  Timeout de connexion en secondes (défaut: 10)"
    echo "  -w  Seuil WARNING en secondes (défaut: 2)"
    echo "  -c  Seuil CRITICAL en secondes (défaut: 5)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.185 -p 27017 -u admin -P secret"
    echo "  $(basename "$0") -H db.exemple.com -p 27017 -u admin -P secret -w 1 -c 3 -t 15"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Connexion réussie dans les seuils"
    echo "  1 = WARNING  Temps de réponse élevé"
    echo "  2 = CRITICAL Connexion refusée ou temps de réponse dépassant le seuil critique"
    echo "  3 = UNKNOWN  Client absent, timeout dépassé, ou erreur inattendue"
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

# ── Vérification du client MongoDB ────────────────────────────────────────
MONGO_CMD=""
if command -v mongosh > /dev/null 2>&1; then
    MONGO_CMD="mongosh"
elif command -v mongo > /dev/null 2>&1; then
    MONGO_CMD="mongo"
else
    echo "UNKNOWN - Client mongosh non installé sur ce système"
    exit $UNKNOWN
fi

# ── Mesure du temps de réponse avec timeout configurable ──────────────────
START=$(date +%s%N)
# L'authentification est faite par le script, qui lit le mot de passe dans son
# environnement : en argument, il se lirait dans la liste des processus
cmd_stderr=$(MONGO_UTILISATEUR="$db_user" MONGO_MOT_DE_PASSE="$db_pass" timeout "$db_timeout" "$MONGO_CMD" \
    --quiet --host "$db_host" --port "$db_port" admin \
    --eval 'db.auth(process.env.MONGO_UTILISATEUR, process.env.MONGO_MOT_DE_PASSE); db.runCommand({ping: 1})' 2>&1 >/dev/null)
MONGO_EXIT=$?
END=$(date +%s%N)

RESPONSE_TIME=$(LC_ALL=C awk -v d="$((END - START))" 'BEGIN { printf "%.3f", d / 1e9 }')
PERFDATA="'response_time'=${RESPONSE_TIME}s;${warn_time};${crit_time};0"

# ── Analyse du résultat ────────────────────────────────────────────────────
if [[ $MONGO_EXIT -eq 124 ]]; then
    echo "UNKNOWN - Timeout connexion MongoDB (${db_timeout}s dépassé) sur $db_host:$db_port | $PERFDATA"
    exit $UNKNOWN
elif [[ $MONGO_EXIT -ne 0 ]]; then
    if echo "$cmd_stderr" | grep -qi "connection refused\|ECONNREFUSED\|refused"; then
        echo "CRITICAL - Connexion refusée par MongoDB sur $db_host:$db_port | $PERFDATA"
        exit $CRITICAL
    else
        echo "UNKNOWN - Erreur lors de la connexion à MongoDB sur $db_host:$db_port | $PERFDATA"
        exit $UNKNOWN
    fi
fi

if LC_ALL=C awk -v a="$RESPONSE_TIME" -v b="$crit_time" 'BEGIN { exit !(a + 0 > b + 0) }'; then
    echo "CRITICAL - MongoDB répond mais trop lentement: ${RESPONSE_TIME}s | $PERFDATA"
    exit $CRITICAL
elif LC_ALL=C awk -v a="$RESPONSE_TIME" -v b="$warn_time" 'BEGIN { exit !(a + 0 > b + 0) }'; then
    echo "WARNING - MongoDB répond lentement: ${RESPONSE_TIME}s | $PERFDATA"
    exit $WARNING
else
    echo "OK - MongoDB accessible, temps de réponse: ${RESPONSE_TIME}s | $PERFDATA"
    exit $OK
fi
