#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_port_tcp.sh
# Description : Vérifie l'accessibilité TCP d'un port sur un hôte
# Date        : 2026-12-22
# Version     : 2.1
# Usage       : ./check_port_tcp.sh -H <host> -p <port> [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification du port 80 :
#   ./check_port_tcp.sh -H 10.172.120.185 -p 80
#
#   Vérification d'un port non standard avec timeout :
#   ./check_port_tcp.sh -H 10.172.120.185 -p 8443 -t 5
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_port_tcp.sh -H $HOSTADDRESS$ -p $_SERVICEPORT$$ -t $_SERVICETIMEOUT$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_port_tcp]=/usr/lib/nagios/plugins/check_port_tcp.sh -H $ARG1$ -p $ARG2$ -t $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_port_tcp -a $HOSTADDRESS$ $_SERVICEPORT$$ $_SERVICETIMEOUT$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_port_tcp : /usr/lib/nagios/plugins/check_port_tcp.sh -H $ARG1$ -p $ARG2$ -t $ARG3$
#   Commande Centreon :
#   check_port_tcp!$HOSTADDRESS$!$_SERVICEPORT$$!$_SERVICETIMEOUT$$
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
    echo "Usage : $(basename "$0") -H <host> -p <port> [-t <timeout>]"
    echo ""
    echo "  -H  Hôte ou IP à vérifier (obligatoire)"
    echo "  -p  Port TCP à tester (obligatoire)"
    echo "  -t  Timeout en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
host=""
port=""
timeout=10

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:p:t:h" opt; do
    case $opt in
        H) host="$OPTARG" ;;
        p) port="$OPTARG" ;;
        t) timeout="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${host:-}" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }
[[ -z "${port:-}" ]] && { echo "UNKNOWN - Port manquant (-p)"; exit $UNKNOWN; }

# ── Vérification que nc est disponible ────────────────────────────────────
if ! command -v nc > /dev/null 2>&1; then
    echo "UNKNOWN - nc (netcat) n'est pas installé"
    exit $UNKNOWN
fi

# ── Test de connectivité TCP ───────────────────────────────────────────────
timeout "$((timeout + 2))" nc -z -w "$timeout" "$host" "$port" > /dev/null 2>&1
NC_EXIT=$?

if [[ "$NC_EXIT" -eq 0 ]]; then
    echo "OK - Port $port accessible sur $host | 'statut'=0;1;2;0;2"
    exit $OK
else
    echo "CRITICAL - Port $port inaccessible sur $host | 'statut'=2;1;2;0;2"
    exit $CRITICAL
fi
