#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_synology_dsm_update.sh
# Description : Vérifie via SNMP si une mise à jour DSM est disponible sur un NAS Synology
# Date        : 2026-12-22
# Version     : 2.1
# Usage       : ./check_synology_dsm_update.sh <ip_nas> [communauté_snmp]
# Codes retour: 0=OK 2=CRITICAL (MAJ disponible) 3=UNKNOWN (SNMP injoignable)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec communauté par défaut (public) :
#   ./check_synology_dsm_update.sh 10.172.120.198
#
#   Avec communauté personnalisée :
#   ./check_synology_dsm_update.sh 10.172.120.198 macommunaute
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_synology_dsm_update.sh $HOSTADDRESS$ $_HOSTSNMPCOMMUNITY$
#
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

if [[ "${1:-}" == "-h" ]]; then
    echo "Usage: $(basename "$0") <ip_nas> [communauté]"
    exit $UNKNOWN
fi

# OID Synology : upgradeAvailable (1=dispo 2=à jour 3=connexion 4=déconnecté)
readonly OID_DSM_UPGRADE=".1.3.6.1.4.1.6574.1.5.4.0"

hote="${1:-}"
communaute="${2:-public}"

if [[ -z "$hote" ]]; then
    echo "UNKNOWN - Adresse IP du NAS manquante (usage : $(basename "$0") <ip_nas> [communauté])"
    exit $UNKNOWN
fi

if ! command -v snmpget &>/dev/null; then
    echo "UNKNOWN - snmpget introuvable dans le PATH"
    exit $UNKNOWN
fi

valeur=$(snmpget -v 2c -c "$communaute" -Oqv "$hote" "$OID_DSM_UPGRADE" 2>/dev/null)

case "$valeur" in
    1) echo "CRITICAL - Mise à jour DSM disponible ! | 'maj_disponible'=1;;;0;1"; exit $CRITICAL ;;
    2) echo "OK - DSM est à jour | 'maj_disponible'=0;;;0;1"; exit $OK ;;
    3) echo "UNKNOWN - Synology vérifie les mises à jour (connexion en cours)"; exit $UNKNOWN ;;
    4) echo "UNKNOWN - Synology déconnecté du serveur de mises à jour"; exit $UNKNOWN ;;
    *) echo "UNKNOWN - Valeur SNMP inattendue : ${valeur:-pas de réponse}"; exit $UNKNOWN ;;
esac
