#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_etat_fichier.sh
# Description : Vérifie l'existence, le type et la lisibilité d'un fichier
# Date        : 2026-05-13
# Version     : 2.0
# Usage       : ./check_etat_fichier.sh -f <chemin_fichier>
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification d'un fichier :
#   ./check_etat_fichier.sh -f /etc/mon_app/config.conf
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_etat_fichier.sh -f $_SERVICEFILEPATH$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_etat_fichier]=/usr/lib/nagios/plugins/check_etat_fichier.sh -f $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_etat_fichier -a $_SERVICEFILEPATH$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_etat_fichier : /usr/lib/nagios/plugins/check_etat_fichier.sh -f $ARG1$
#   Commande Centreon :
#   check_etat_fichier!$_SERVICEFILEPATH$$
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
    echo "Usage : $(basename "$0") -f <chemin_fichier>"
    echo ""
    echo "  -f  Chemin absolu du fichier à vérifier (obligatoire)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes retour : 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN"
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
fichier=""

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "f:h" opt; do
    case $opt in
        f) fichier="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${fichier:-}" ]] && { echo "UNKNOWN - Chemin du fichier manquant (-f)"; exit $UNKNOWN; }

# ── Vérifications d'existence et de permissions ───────────────────────────
if [[ ! -e "$fichier" ]]; then
    echo "CRITICAL - Le fichier $fichier n'existe pas | 'statut'=2;1;2;0;2"
    exit $CRITICAL
fi

if [[ ! -f "$fichier" ]]; then
    echo "CRITICAL - $fichier n'est pas un fichier régulier (répertoire, lien mort...) | 'statut'=2;1;2;0;2"
    exit $CRITICAL
fi

if [[ ! -r "$fichier" ]]; then
    echo "CRITICAL - Le fichier $fichier n'est pas lisible (permissions insuffisantes) | 'statut'=2;1;2;0;2"
    exit $CRITICAL
fi

# ── Lecture réelle pour valider l'accessibilité effective (NFS, disque...) ─
if ! head -c 1 "$fichier" > /dev/null 2>&1; then
    echo "CRITICAL - Le fichier $fichier n'est pas accessible en lecture | 'statut'=2;1;2;0;2"
    exit $CRITICAL
fi

echo "OK - Le fichier $fichier existe et est lisible | 'statut'=0;1;2;0;2"
exit $OK
