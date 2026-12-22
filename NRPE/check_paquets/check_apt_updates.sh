#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_apt_updates.sh
# Description : Vérifie les mises à jour APT disponibles, distingue les MAJ sécurité
# Date        : 2026-12-22
# Version     : 2.1
# Usage       : ./check_apt_updates.sh
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification manuelle des mises à jour disponibles :
#   ./check_apt_updates.sh
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_apt_updates.sh
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_apt_updates]=/usr/lib/nagios/plugins/check_apt_updates.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_apt_updates
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_apt_updates : /usr/lib/nagios/plugins/check_apt_updates.sh
#   Commande Centreon :
#   check_apt_updates
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

if [[ "${1:-}" == "-h" ]]; then
    echo "Usage: $(basename "$0")"
    exit $UNKNOWN
fi

if ! command -v apt-get &>/dev/null; then
    echo "UNKNOWN - apt-get introuvable dans le PATH"
    exit $UNKNOWN
fi

apt-get update -qq 2>/dev/null || true

simulation=$(apt-get -s upgrade 2>/dev/null) || {
    echo "UNKNOWN - Échec de l'appel apt-get -s upgrade"
    exit $UNKNOWN
}

# Un seul awk pour extraire les paquets à mettre à jour et marquer ceux de sécurité
mises_a_jour=$(awk '/^Inst/ {print $2}'                               <<< "${simulation}")
securite=$(awk     '/^Inst/ && tolower($0) ~ /security/ {print $2}'   <<< "${simulation}")

nb_total=$([[ -z "${mises_a_jour}" ]] && echo 0 || echo "${mises_a_jour}" | wc -l)
nb_securite=$([[ -z "${securite}" ]] && echo 0 || echo "${securite}" | wc -l)

perfdata="'updates'=${nb_total};;;0 'security'=${nb_securite};;;0"

if [[ "${nb_total}" -eq 0 ]]; then
    echo "OK - Le système est à jour | ${perfdata}"
    exit $OK
fi

if [[ "${nb_securite}" -gt 0 ]]; then
    paquets_securite=$(echo "${securite}" | tr '\n' ' ')
    echo "CRITICAL - ${nb_total} mise(s) à jour disponible(s) dont ${nb_securite} de sécurité : ${paquets_securite}| ${perfdata}"
    exit $CRITICAL
fi

paquets=$(echo "${mises_a_jour}" | tr '\n' ' ')
echo "WARNING - ${nb_total} mise(s) à jour disponible(s) (aucune de sécurité) : ${paquets}| ${perfdata}"
exit $WARNING
