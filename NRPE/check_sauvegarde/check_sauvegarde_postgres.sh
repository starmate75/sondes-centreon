#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sauvegarde_postgres.sh
# Description : Vérifie la présence d'une sauvegarde PostgreSQL réussie dans le log de la veille
# Date        : 2026-06-10
# Version     : 2.0
# Usage       : ./check_sauvegarde_postgres.sh [-l <fichier_log>]
# Codes retour: 0=OK 2=CRITICAL (pas de sauvegarde) 3=UNKNOWN (log absent)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification manuelle (contrôle la sauvegarde du jour précédent) :
#   ./check_sauvegarde_postgres.sh
#
#   Avec un fichier de log personnalisé :
#   ./check_sauvegarde_postgres.sh -l /var/log/pg_backup.log
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sauvegarde_postgres.sh
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_sauvegarde_postgres]=/usr/lib/nagios/plugins/check_sauvegarde_postgres.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_sauvegarde_postgres
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_sauvegarde_postgres : /usr/lib/nagios/plugins/check_sauvegarde_postgres.sh
#   Commande Centreon :
#   check_sauvegarde_postgres
#
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

fichier_log="/var/log/backup_postgres.log"

while getopts "l:h" opt; do
    case $opt in
        l) fichier_log="$OPTARG" ;;
        h) echo "Usage: $(basename "$0") [-l <fichier_log>]"; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

# Log absent ou illisible → UNKNOWN (impossible de conclure sur la sauvegarde)
if [[ ! -r "$fichier_log" ]]; then
    echo "UNKNOWN - Fichier de log introuvable ou illisible : $fichier_log"
    exit $UNKNOWN
fi

hier=$(date -d "yesterday" '+%F')

if grep "\[$hier" "$fichier_log" 2>/dev/null | grep -q "Sauvegarde OK"; then
    echo "OK - Sauvegarde PostgreSQL du $hier trouvée dans le log | 'sauvegarde_ok'=1;;;0;1"
    exit $OK
else
    echo "CRITICAL - Aucune sauvegarde PostgreSQL OK trouvée pour le $hier | 'sauvegarde_ok'=0;;;0;1"
    exit $CRITICAL
fi
