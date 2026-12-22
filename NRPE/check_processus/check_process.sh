#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_process.sh
# Description : Vérifie qu'une liste de processus sont tous actifs
# Date        : 2026-12-22
# Version     : 2.1
# Usage       : ./check_process.sh -n <proc1,proc2,...>
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de plusieurs processus :
#   ./check_process.sh -n processus1.py,processus2.py
#
#   Vérification d'un processus unique :
#   ./check_process.sh -n mon_daemon
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_process.sh -n $_SERVICEPROCESSES$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_process]=/usr/lib/nagios/plugins/check_process.sh -n $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_process -a $_SERVICEPROCESSES$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_process : /usr/lib/nagios/plugins/check_process.sh -n $ARG1$
#   Commande Centreon :
#   check_process!$_SERVICEPROCESSES$$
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
    echo "Usage : $(basename "$0") -n <processus1,processus2,...>"
    echo ""
    echo "  -n  Liste des processus à vérifier, séparés par des virgules (obligatoire)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemple : $(basename "$0") -n processus1.py,processus2.py,processus3.py"
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
noms_processus=""

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "n:h" opt; do
    case $opt in
        n) noms_processus="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${noms_processus:-}" ]] && { echo "UNKNOWN - Liste de processus manquante (-n)"; exit $UNKNOWN; }

# ── Construction du tableau de processus ──────────────────────────────────
IFS=',' read -ra PROCESSES <<< "$noms_processus"

RUNNING_COUNT=0
TOTAL_PROCESSES=${#PROCESSES[@]}
MISSING_PROCESSES=()

for process in "${PROCESSES[@]}"; do
    process="${process// /}"
    # Le noyau tronque le nom des processus à 15 caractères
    if pgrep -x "${process:0:15}" > /dev/null 2>&1; then
        (( RUNNING_COUNT++ ))
    else
        MISSING_PROCESSES+=("$process")
    fi
done

MISSING_LIST=$(IFS=","; echo "${MISSING_PROCESSES[*]:-}")
PERFDATA="'processes_running'=$RUNNING_COUNT;$TOTAL_PROCESSES;$TOTAL_PROCESSES;0;$TOTAL_PROCESSES"

if [[ "$RUNNING_COUNT" -eq "$TOTAL_PROCESSES" ]]; then
    echo "OK - Tous les processus sont actifs | $PERFDATA"
    exit $OK
else
    echo "CRITICAL - $RUNNING_COUNT/$TOTAL_PROCESSES processus actifs. Manquant(s): $MISSING_LIST | $PERFDATA"
    exit $CRITICAL
fi
