#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_update_docker.sh
# Description : Vérifie l'ancienneté de l'image Docker d'un conteneur
# Date        : 2026-12-22
# Version     : 2.1
# Usage       : ./check_update_docker.sh -n <conteneur> [-w <warn_days>] [-c <crit_days>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de l'ancienneté d'une image :
#   ./check_update_docker.sh -n nginx
#
#   Avec seuils personnalisés :
#   ./check_update_docker.sh -n mon_app -w 14 -c 30
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_update_docker.sh -n $_SERVICECONTAINER$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_update_docker]=/usr/lib/nagios/plugins/check_update_docker.sh -n $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_update_docker -a $_SERVICECONTAINER$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_update_docker : /usr/lib/nagios/plugins/check_update_docker.sh -n $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_update_docker!$_SERVICECONTAINER$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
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
    echo "Usage : $(basename "$0") -n <conteneur> [-w <warn_days>] [-c <crit_days>]"
    echo ""
    echo "  -n  Nom du conteneur Docker (obligatoire)"
    echo "  -w  Seuil WARNING : image plus vieille que X jours (défaut: 30)"
    echo "  -c  Seuil CRITICAL : image plus vieille que X jours (défaut: 90)"
    echo "  -h  Afficher cette aide"
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
conteneur=""
warn_days=30
crit_days=90

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "n:w:c:h" opt; do
    case $opt in
        n) conteneur="$OPTARG" ;;
        w) warn_days="$OPTARG" ;;
        c) crit_days="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${conteneur:-}" ]] && { echo "UNKNOWN - Nom du conteneur manquant (-n)"; exit $UNKNOWN; }

# ── Récupération de l'ID de l'image ───────────────────────────────────────
IMAGE_ID=$(timeout 15 docker inspect --format '{{.Image}}' "$conteneur" 2>/dev/null)
if [[ -z "$IMAGE_ID" ]]; then
    echo "UNKNOWN - Conteneur $conteneur introuvable"
    exit $UNKNOWN
fi

IMAGE_DATE=$(timeout 15 docker inspect --format '{{.Created}}' "$IMAGE_ID" 2>/dev/null | cut -dT -f1)
if [[ -z "$IMAGE_DATE" ]]; then
    echo "UNKNOWN - Impossible de récupérer la date de l'image pour $conteneur"
    exit $UNKNOWN
fi

IMAGE_TIMESTAMP=$(date -d "$IMAGE_DATE" +%s)
NOW_TIMESTAMP=$(date +%s)
AGE_DAYS=$(( (NOW_TIMESTAMP - IMAGE_TIMESTAMP) / 86400 ))

PERFDATA="image_age=${AGE_DAYS}days;${warn_days};${crit_days};0"

if [[ "$AGE_DAYS" -ge "$crit_days" ]]; then
    echo "CRITICAL - Image de $conteneur vieille de $AGE_DAYS jours | $PERFDATA"
    exit $CRITICAL
elif [[ "$AGE_DAYS" -ge "$warn_days" ]]; then
    echo "WARNING - Image de $conteneur vieille de $AGE_DAYS jours | $PERFDATA"
    exit $WARNING
else
    echo "OK - Image de $conteneur vieille de $AGE_DAYS jours | $PERFDATA"
    exit $OK
fi
