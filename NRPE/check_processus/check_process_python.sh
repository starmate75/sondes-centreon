#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_process_python.sh
# Description : Compte les processus Python actifs et alerte sous un seuil minimum
# Date        : 2026-12-22
# Version     : 2.1
# Usage       : ./check_process_python.sh [-c <crit_min>] [-w <warn_min>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuil critical par défaut :
#   ./check_process_python.sh
#
#   Avec seuils minimum personnalisés :
#   ./check_process_python.sh -c 2 -w 3
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_process_python.sh -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_process_python]=/usr/lib/nagios/plugins/check_process_python.sh -c $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_process_python -a $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_process_python : /usr/lib/nagios/plugins/check_process_python.sh -c $ARG1$
#   Commande Centreon :
#   check_process_python!$_SERVICECRITICAL$$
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
    echo "Usage : $(basename "$0") [-c <crit_min>] [-w <warn_min>]"
    echo ""
    echo "  -c  Seuil CRITICAL : alerte si nombre de processus Python <= N (défaut: 0, soit aucun processus)"
    echo "  -w  Seuil WARNING  : alerte si nombre de processus Python <= N (défaut: désactivé)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Note : les seuils représentent des minimums. Si le nombre de processus"
    echo "       est inférieur ou égal au seuil, l'alerte se déclenche."
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
seuil_crit=0
seuil_warn=-1

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "c:w:h" opt; do
    case $opt in
        c) seuil_crit="$OPTARG" ;;
        w) seuil_warn="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

# ── Comptage des processus python/python3 (exclut grep, vim, etc.) ────────
NB_PROCESSUS=$(pgrep -x 'python[0-9.]*' | wc -l)

seuil_warn_perf=""
[[ "$seuil_warn" -ge 0 ]] && seuil_warn_perf="$seuil_warn"
PERFDATA="'python_processes'=${NB_PROCESSUS};${seuil_warn_perf};${seuil_crit};0"

if [[ "$NB_PROCESSUS" -le "$seuil_crit" ]]; then
    echo "CRITICAL - Seulement $NB_PROCESSUS processus Python actifs | $PERFDATA"
    exit $CRITICAL
elif [[ "$seuil_warn" -ge 0 && "$NB_PROCESSUS" -le "$seuil_warn" ]]; then
    echo "WARNING - Seulement $NB_PROCESSUS processus Python actifs | $PERFDATA"
    exit $WARNING
else
    echo "OK - $NB_PROCESSUS processus Python actifs | $PERFDATA"
    exit $OK
fi
