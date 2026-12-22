#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nb_fichiers_max.sh
# Description : Alerte si trop de fichiers dans un répertoire (queue de traitement, logs)
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_nb_fichiers_max.sh -d <repertoire> -e <extension> -w <warning> -c <critical>
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification d'une queue de traitement :
#   ./check_nb_fichiers_max.sh -d /var/spool/import -e dat -w 5 -c 8
#
#   Surveillance de fichiers temporaires :
#   ./check_nb_fichiers_max.sh -d /tmp/processing -e tmp -w 10 -c 20
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_nb_fichiers_max.sh -d $_SERVICEPATH$$ -e $_SERVICEEXT$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_nb_fichiers_max]=/usr/lib/nagios/plugins/check_nb_fichiers_max.sh -d $ARG1$ -e $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_nb_fichiers_max -a $_SERVICEPATH$$ $_SERVICEEXT$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_nb_fichiers_max : /usr/lib/nagios/plugins/check_nb_fichiers_max.sh -d $ARG1$ -e $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   check_nb_fichiers_max!$_SERVICEPATH$$!$_SERVICEEXT$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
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
    echo "Usage : $(basename "$0") -d <repertoire> [-e <extension>] [-w <warning>] [-c <critical>]"
    echo ""
    echo "  -d  Répertoire à analyser (obligatoire)"
    echo "  -e  Extension des fichiers à compter, sans le point (défaut: dat)"
    echo "  -w  Seuil WARNING  : alerte si nombre de fichiers >  N (défaut: 5)"
    echo "  -c  Seuil CRITICAL : alerte si nombre de fichiers >  N (défaut: 8)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Comportement : OK si nombre <= warn, WARNING si > warn, CRITICAL si > crit"
    echo "Usage type   : queue de traitement, fichiers en attente, logs accumulés"
    echo ""
    echo "Exemple : $(basename "$0") -d /var/spool/import -e dat -w 5 -c 8"
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
repertoire=""
extension="dat"
seuil_warn=5
seuil_crit=8

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "d:e:w:c:h" opt; do
    case $opt in
        d) repertoire="$OPTARG" ;;
        e) extension="$OPTARG" ;;
        w) seuil_warn="$OPTARG" ;;
        c) seuil_crit="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
if [[ -z "${repertoire:-}" ]]; then
    echo "UNKNOWN - Répertoire manquant (-d)"
    exit $UNKNOWN
fi

# ── Vérification de l'existence du répertoire ─────────────────────────────
if [[ ! -d "$repertoire" ]]; then
    echo "CRITICAL - Répertoire introuvable : $repertoire"
    exit $CRITICAL
fi
if [[ ! -r "$repertoire" || ! -x "$repertoire" ]]; then
    echo "UNKNOWN - Répertoire illisible par $(id -un) : $repertoire"
    exit $UNKNOWN
fi

# ── Comptage des fichiers ──────────────────────────────────────────────────
nombre=$(find "$repertoire" -maxdepth 1 -type f -name "*.${extension}" | wc -l)

perfdata="'fichiers'=${nombre};${seuil_warn};${seuil_crit};0"

if [[ "$nombre" -gt "$seuil_crit" ]]; then
    echo "CRITICAL - ${nombre} fichiers .${extension} dans ${repertoire} (seuil critique : ${seuil_crit}) | ${perfdata}"
    exit $CRITICAL
elif [[ "$nombre" -gt "$seuil_warn" ]]; then
    echo "WARNING - ${nombre} fichiers .${extension} dans ${repertoire} (seuil warning : ${seuil_warn}) | ${perfdata}"
    exit $WARNING
else
    echo "OK - ${nombre} fichiers .${extension} dans ${repertoire} | ${perfdata}"
    exit $OK
fi
