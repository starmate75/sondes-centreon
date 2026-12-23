#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_hue_ampoules_globale.sh
# Description : Vérifie la joignabilité des ampoules Philips Hue
# Date        : 2026-12-23
# Version     : 2.4
# Usage       : ./check_hue_ampoules_globale.sh -H <bridge_ip> [-T <token>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification des ampoules Hue :
#   ./check_hue_ampoules_globale.sh -H 10.172.120.225
#
#   Avec timeout personnalisé :
#   ./check_hue_ampoules_globale.sh -H 10.172.120.225 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_hue_ampoules_globale.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_hue_ampoules_globale]=/usr/lib/nagios/plugins/check_hue_ampoules_globale.sh -H $ARG1$ -T $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_hue_ampoules_globale -a $HOSTADDRESS$ $_HOSTTOKEN$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_hue_ampoules_globale : /usr/lib/nagios/plugins/check_hue_ampoules_globale.sh -H $ARG1$ -T $ARG2$
#   Commande Centreon :
#   check_hue_ampoules_globale!$HOSTADDRESS$!$_HOSTTOKEN$
#
# =============================================================================
# =============================================================================

readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

# Valeurs par défaut
HOST=""
TOKEN=""
TIMEOUT=10

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

usage() {
    echo "Usage: $(basename "$0") -H <bridge_ip> [-T <token>] [-t <timeout>]"
    echo "  -H  Adresse IP du bridge Hue (obligatoire)"
    echo "  -T  Token API Hue (défaut : TOKEN_HUE de /etc/centreon/hue_credentials.conf)"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Aide"
    exit $STATE_UNKNOWN
}

while getopts "H:T:t:h" opt; do
    case $opt in
        H) HOST="$OPTARG" ;;
        T) TOKEN="$OPTARG" ;;
        t) TIMEOUT="$OPTARG" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit $STATE_UNKNOWN ;;
    esac
done

# Sans -T, la clé vient du fichier : elle n'apparaît pas dans la liste des processus
if [[ -z "${TOKEN:-}" && -r /etc/centreon/hue_credentials.conf ]]; then
    # shellcheck source=/dev/null
    source /etc/centreon/hue_credentials.conf
    TOKEN="${TOKEN_HUE:-}"
fi
if [[ -z "${HOST}" || -z "${TOKEN}" ]]; then
    echo "UNKNOWN - Adresse du bridge (-H) ou clé Hue manquante (-T, ou TOKEN_HUE dans /etc/centreon/hue_credentials.conf)"
    usage
fi

command -v jq &>/dev/null || { echo "UNKNOWN - jq n'est pas installé sur ce système"; exit $STATE_UNKNOWN; }

REPONSE=$(curl -s --max-time "${TIMEOUT}" --config <(option_curl url "http://${HOST}/api/${TOKEN}/lights") 2>/dev/null)
CURL_EXIT=$?

if [[ $CURL_EXIT -ne 0 ]]; then
    echo "UNKNOWN - Impossible de joindre le bridge Hue - code curl: $CURL_EXIT"
    exit $STATE_UNKNOWN
fi

# « jq -e . » et non « jq empty », qui accepte une réponse vide
if ! echo "$REPONSE" | jq -e . &>/dev/null; then
    echo "UNKNOWN - Réponse invalide du bridge Hue (JSON malformé)"
    exit $STATE_UNKNOWN
fi

if echo "$REPONSE" | jq -e '.[0].error' &>/dev/null; then
    echo "UNKNOWN - Erreur API Hue : $(echo "$REPONSE" | jq -r '.[0].error.description')"
    exit $STATE_UNKNOWN
fi

if [[ "$(echo "$REPONSE" | jq 'length')" == "0" ]]; then
    echo "UNKNOWN - Aucune ampoule rendue par le bridge Hue"
    exit $STATE_UNKNOWN
fi

ko=()
while read -r ligne; do
    nom=$(echo "$ligne" | jq -r '.name')
    etat=$(echo "$ligne" | jq -r '.state.reachable')
    if [[ "$etat" != "true" ]]; then
        ko+=("$nom")
    fi
done < <(echo "$REPONSE" | jq -c '.[]')

total=$(echo "$REPONSE" | jq 'length')
ko_count=${#ko[@]}
ok_count=$((total - ko_count))

if [[ $ko_count -eq 0 ]]; then
    echo "OK - ${total} ampoules joignables | 'joignables'=${total};; 'hs'=0;1;2;;"
    exit $STATE_OK
else
    echo "CRITICAL - ${ko_count} ampoule(s) HS : ${ko[*]} | 'joignables'=${ok_count};; 'hs'=${ko_count};1;2;;"
    exit $STATE_CRITICAL
fi
