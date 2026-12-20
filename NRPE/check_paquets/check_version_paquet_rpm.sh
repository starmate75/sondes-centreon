#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# Nom         : check_version_paquet_rpm.sh
# Description : Check Centreon - Version d'un paquet RPM
# Version     : 1.1
# Usage       : ./check_version_paquet_rpm.sh <nom_du_paquet>
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de la version d'un paquet RPM :
#   ./check_version_paquet_rpm.sh nginx
#
#   Vérification d'OpenSSH :
#   ./check_version_paquet_rpm.sh openssh-server
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_version_paquet_rpm.sh $_SERVICEPACKAGE$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_version_paquet_rpm]=/usr/lib/nagios/plugins/check_version_paquet_rpm.sh $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_version_paquet_rpm -a $_SERVICEPACKAGE$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_version_paquet_rpm : /usr/lib/nagios/plugins/check_version_paquet_rpm.sh $ARG1$
#   Commande Centreon :
#   check_version_paquet_rpm!$_SERVICEPACKAGE$$
#
# =============================================================================
# =============================================================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
if [[ -z "$1" ]]; then
    echo "UNKNOWN - Aucun paquet spécifié"
    exit $UNKNOWN
fi

PACKAGE="$1"

# Recherche exacte (la plus fiable)
VERSION=$(rpm -q --queryformat '%{VERSION}-%{RELEASE}' "$PACKAGE" 2>/dev/null)

if [[ -n "$VERSION" && "$VERSION" != *"n'est pas installé"* ]]; then
    echo "OK - $PACKAGE $VERSION | 'statut'=0;1;2;0;2"
    exit $OK
else
    # Recherche approximative (si le nom exact n'existe pas)
    RESULT=$(rpm -qa --queryformat '%{NAME} %{VERSION}-%{RELEASE}\n' 2>/dev/null | grep -i "^$PACKAGE " | head -1)
    
    if [[ -n "$RESULT" ]]; then
        echo "OK - $RESULT (paquet proche trouvé) | 'statut'=0;1;2;0;2"
        exit $OK
    else
        echo "CRITICAL - Paquet '$PACKAGE' non trouvé | 'statut'=2;1;2;0;2"
        exit $CRITICAL
    fi
fi
