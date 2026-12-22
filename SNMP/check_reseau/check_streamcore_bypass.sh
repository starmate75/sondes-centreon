#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_streamcore_bypass.sh
# Description : Vérifie via SNMP qu'un équipement Streamcore n'est pas en mode bypass
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_streamcore_bypass.sh <ip> [communauté]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification du mode bypass avec communauté SNMP par défaut :
#   ./check_streamcore_bypass.sh 10.172.120.185
#
#   Avec communauté SNMP personnalisée :
#   ./check_streamcore_bypass.sh 10.172.120.185 monitorread
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_streamcore_bypass.sh $HOSTADDRESS$ $_HOSTSNMPCOMMUNITY$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_streamcore_bypass]=/usr/lib/nagios/plugins/check_streamcore_bypass.sh $ARG1$ $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_streamcore_bypass -a $HOSTADDRESS$ $_HOSTSNMPCOMMUNITY$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_streamcore_bypass : /usr/lib/nagios/plugins/check_streamcore_bypass.sh $ARG1$ $ARG2$
#   Commande Centreon :
#   check_streamcore_bypass!$HOSTADDRESS$!$_HOSTSNMPCOMMUNITY$$
#
# =============================================================================
# =============================================================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

if [[ "${1:-}" == "-h" ]]; then
    echo "Usage: $(basename "$0") <ip> [communauté]"
    exit $UNKNOWN
fi
IP="${1:-}"
COMMUNITY="${2:-public}"

[[ -z "$IP" ]] && { echo "UNKNOWN - Usage: $0 <ip> [communauté_snmp]"; exit $UNKNOWN; }

VALUE=$(snmpget -v2c -c "$COMMUNITY" "$IP" SNMPv2-MIB::sysDescr.0 2>/dev/null) || {
    echo "CRITICAL - impossible d'interroger $IP | 'statut'=2;1;2;0;2"
    exit $CRITICAL
}

if [[ -z "$VALUE" ]]; then
    echo "UNKNOWN - $IP : description SNMP vide"
    exit $UNKNOWN
fi

if echo "$VALUE" | grep -iq "bypass"; then
    echo "CRITICAL - Bypass détecté : $VALUE | 'statut'=2;1;2;0;2"
    exit $CRITICAL
fi

echo "OK - Mode normal : $VALUE | 'statut'=0;1;2;0;2"
exit $OK
