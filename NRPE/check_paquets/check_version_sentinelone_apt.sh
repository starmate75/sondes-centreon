#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_version_sentinelone_apt.sh
# Description : Vérifie la présence de l'agent SentinelOne et affiche sa version
# Date        : 2026-12-22
# Version     : 2.1
# Usage       : ./check_version_sentinelone_apt.sh
# Codes retour: 0=OK 2=CRITICAL (agent absent) 3=UNKNOWN (dpkg indisponible)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de la version SentinelOne installée :
#   ./check_version_sentinelone_apt.sh
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_version_sentinelone_apt.sh
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_version_sentinelone_apt]=/usr/lib/nagios/plugins/check_version_sentinelone_apt.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_version_sentinelone_apt
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_version_sentinelone_apt : /usr/lib/nagios/plugins/check_version_sentinelone_apt.sh
#   Commande Centreon :
#   check_version_sentinelone_apt
#
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

if [[ "${1:-}" == "-h" ]]; then
    echo "Usage: $(basename "$0")"
    exit $UNKNOWN
fi

# dpkg indisponible (système non Debian/Ubuntu) → UNKNOWN
if ! command -v dpkg >/dev/null 2>&1; then
    echo "UNKNOWN - dpkg indisponible sur ce système (sonde réservée aux hôtes APT)"
    exit $UNKNOWN
fi

version_sentinelone=$(dpkg -l 2>/dev/null | awk '/sentinel/ {print $3; exit}')

# Agent absent → CRITICAL : un hôte supervisé par cette sonde doit avoir SentinelOne
if [[ -z "$version_sentinelone" ]]; then
    echo "CRITICAL - Agent SentinelOne absent du système | 'present'=0;;;0;1"
    exit $CRITICAL
fi

echo "OK - SentinelOne version $version_sentinelone | 'present'=1;;;0;1"
exit $OK
