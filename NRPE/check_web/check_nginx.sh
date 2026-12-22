#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nginx.sh
# Description : Vérifie l'état du service nginx via systemd
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_nginx.sh
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de l'état du service nginx :
#   ./check_nginx.sh
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_nginx.sh
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_nginx]=/usr/lib/nagios/plugins/check_nginx.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_nginx
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_nginx : /usr/lib/nagios/plugins/check_nginx.sh
#   Commande Centreon :
#   check_nginx
#
# =============================================================================
# =============================================================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
if [[ "${1:-}" == "-h" ]]; then
    echo "Usage: $(basename "$0")"
    echo "  Vérifie que le service nginx est actif"
    exit $UNKNOWN
fi

STATE=$(timeout 10 systemctl is-active nginx 2>/dev/null)

case "$STATE" in
    active)
        echo "OK - service nginx UP | 'statut'=0;1;2;0;2"
        exit $OK
        ;;
    activating)
        echo "WARNING - service nginx en cours de démarrage | 'statut'=1;1;2;0;2"
        exit $WARNING
        ;;
    inactive|failed)
        echo "CRITICAL - service nginx DOWN (état: $STATE) | 'statut'=2;1;2;0;2"
        exit $CRITICAL
        ;;
    *)
        echo "UNKNOWN - état inattendu du service nginx : $STATE"
        exit $UNKNOWN
        ;;
esac
