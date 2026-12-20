#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_api_jeton.sh
# Description : Vérifie que le jeton d'accès à l'API Sewan déposé par
#               renouveler_jeton_sewan.sh est encore valide et lisible par les
#               sondes. Deux états seulement : OK tant que le jeton est valide,
#               CRITICAL dès qu'il ne l'est plus. Le renouvellement intervient
#               bien avant l'expiration : un jeton expiré signifie que le cron
#               ne tourne plus ou échoue depuis des heures, jamais un aléa.
#               Lecture de fichiers uniquement, aucun appel à Keycloak ni à
#               l'API : l'acceptation du jeton par Sewan relève de
#               check_sewan_api.sh.
# Date        : 2026-09-10
# Version     : 1.0
# Usage       : ./check_sewan_api_jeton.sh [-d <rep>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle du jeton déposé dans le répertoire de production :
#   ./check_sewan_api_jeton.sh -d /var/lib/centreon/sewan
#
#   --- Intégration Centreon (exécution locale sur le poller qui porte le cron) ---
#   Commande Centreon :
#   $USER1$/check_sewan_api_jeton.sh -d /var/lib/centreon/sewan
# =============================================================================

set -uo pipefail
IFS=$'\n\t'
export LC_ALL=C

readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly STATE_OK=0
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

# Affiche l'aide et quitte
afficher_aide() {
    echo "Usage : $(basename "$0") [-d <rep>]"
    echo ""
    echo "  -d  Répertoire où renouveler_jeton_sewan.sh dépose le jeton (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       jeton présent, lisible et non expiré"
    echo "  2 = CRITICAL jeton absent, illisible ou expiré"
    echo "  3 = UNKNOWN  option invalide"
    exit $STATE_OK
}

# Convertit un epoch en date lisible
date_lisible() {
    date -d "@$1" '+%d/%m/%Y %H:%M'
}

# Convertit une durée en secondes en « X h YY min »
duree_lisible() {
    printf '%d h %02d min' $(( $1 / 3600 )) $(( $1 % 3600 / 60 ))
}

# Décrit propriétaire et droits d'un fichier, pour diagnostiquer un dépôt fait sous le mauvais utilisateur
droits_fichier() {
    stat -c '%U:%G %a' "$1" 2>/dev/null || echo "droits inconnus"
}

rep_cache="$REP_CACHE_DEFAUT"

while getopts ":d:h" opt; do
    case $opt in
        d) rep_cache="${OPTARG%/}" ;;
        h) afficher_aide ;;
        :) echo "UNKNOWN - Valeur manquante pour l'option -${OPTARG}"; exit $STATE_UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

fichier_jeton="${rep_cache}/jeton"
fichier_expiration="${rep_cache}/jeton.expiration"
utilisateur=$(id -un 2>/dev/null || echo "uid $(id -u)")

if [[ ! -e "$fichier_jeton" ]]; then
    echo "CRITICAL - Aucun jeton Sewan dans ${fichier_jeton} — renouveler_jeton_sewan.sh n'a jamais tourné avec -d ${rep_cache}"
    exit $STATE_CRITICAL
fi
if [[ ! -r "$fichier_jeton" ]]; then
    echo "CRITICAL - Jeton Sewan illisible par ${utilisateur} : ${fichier_jeton} ($(droits_fichier "$fichier_jeton")) — les sondes Sewan ne peuvent pas s'authentifier"
    exit $STATE_CRITICAL
fi
if [[ ! -s "$fichier_jeton" ]]; then
    echo "CRITICAL - Jeton Sewan vide : ${fichier_jeton}"
    exit $STATE_CRITICAL
fi
if [[ ! -e "$fichier_expiration" ]]; then
    echo "CRITICAL - Date d'expiration du jeton Sewan absente : ${fichier_expiration}"
    exit $STATE_CRITICAL
fi
if [[ ! -r "$fichier_expiration" ]]; then
    echo "CRITICAL - Date d'expiration du jeton Sewan illisible par ${utilisateur} : ${fichier_expiration} ($(droits_fichier "$fichier_expiration"))"
    exit $STATE_CRITICAL
fi

expiration=$(< "$fichier_expiration")
if [[ ! "$expiration" =~ ^[0-9]+$ ]]; then
    echo "CRITICAL - Date d'expiration du jeton Sewan invalide dans ${fichier_expiration}"
    exit $STATE_CRITICAL
fi

maintenant=$(date +%s)
reste=$(( expiration - maintenant ))

if (( reste <= 0 )); then
    echo "CRITICAL - Jeton Sewan expiré le $(date_lisible "$expiration"), depuis $(duree_lisible $(( -reste ))) — renouvellement arrêté ou en échec (journalctl -t renouveler_jeton_sewan) | 'duree_restante'=0s;;;0"
    exit $STATE_CRITICAL
fi

echo "OK - Jeton Sewan valide jusqu'au $(date_lisible "$expiration") (reste $(duree_lisible "$reste")) | 'duree_restante'=${reste}s;;;0"
exit $STATE_OK
