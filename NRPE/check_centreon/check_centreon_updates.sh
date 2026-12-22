#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_centreon_updates.sh
# Description : Vérifie les mises à jour disponibles pour les paquets Centreon (DNF sur EL, APT sur Debian)
# Date        : 2026-12-22
# Version     : 2.3
# Usage       : ./check_centreon_updates.sh
# Codes retour: 0=OK 1=WARNING (MAJ disponibles) 3=UNKNOWN (gestionnaire de paquets indisponible)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification manuelle :
#   ./check_centreon_updates.sh
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_centreon_updates.sh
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

if command -v dnf &>/dev/null; then
    # Cache système (-C) : avec metadata_expire=0, un appel en ligne interroge
    # tous les dépôts et dépasse le timeout moteur au démarrage.
    # check-update : 0 = rien, 100 = mises à jour disponibles, autre = échec
    liste=$(timeout 40 dnf -C -q check-update 'centreon*' 2>/dev/null)
    code=$?
    if [[ ${code} -ne 0 && ${code} -ne 100 ]]; then
        echo "UNKNOWN - Échec de l'appel dnf check-update"
        exit $UNKNOWN
    fi
    mises_a_jour=$(awk '$1 ~ /\.(x86_64|noarch)$/ {sub(/\.(x86_64|noarch)$/, "", $1); print $1}' <<< "${liste}")
elif command -v apt-get &>/dev/null; then
    timeout 30 apt-get update -qq 2>/dev/null || true
    simulation=$(timeout 20 apt-get -s upgrade 2>/dev/null) || {
        echo "UNKNOWN - Échec de l'appel apt-get -s upgrade"
        exit $UNKNOWN
    }
    mises_a_jour=$(awk '/^Inst/ && tolower($0) ~ /centreon/ {print $2}' <<< "${simulation}")
else
    echo "UNKNOWN - ni dnf ni apt-get dans le PATH"
    exit $UNKNOWN
fi

nb=$([[ -z "${mises_a_jour}" ]] && echo 0 || echo "${mises_a_jour}" | wc -l)

if [[ "${nb}" -eq 0 ]]; then
    echo "OK - Centreon est à jour | 'updates'=0;;;0"
    exit $OK
fi

paquets=$(echo "${mises_a_jour}" | tr '\n' ' ')
echo "WARNING - ${nb} paquet(s) Centreon à mettre à jour : ${paquets}| 'updates'=${nb};;;0"
exit $WARNING
