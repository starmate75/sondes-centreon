#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_fleet_conditions.sh
# Description : Remonte les conditions (alertes) actives de toute la flotte
#               Scale Computing via l'API cloud SC//Fleet Manager. En une
#               exécution, agrège les conditions déclenchées de tous les
#               clusters de l'organisation et n'alerte que sur les niveaux
#               WARNING et CRITICAL — les niveaux INFO/NOTICE (ex.
#               alerts.unconfigured, présent partout) sont ignorés par défaut.
#               Repose sur le champ "value" (chaîne "true" = déclenchée).
# Date        : 2026-12-23
# Version     : 1.5
# Usage       : ./check_scale_fleet_conditions.sh [-U <url>] [-e <regex>] [-n] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Conditions WARNING/CRITICAL actives sur toute la flotte :
#   ./check_scale_fleet_conditions.sh
#
#   En remontant aussi les NOTICE (traités comme WARNING) :
#   ./check_scale_fleet_conditions.sh -n
#
#   En excluant des noms de conditions (regex ERE) :
#   ./check_scale_fleet_conditions.sh -e 'updateInProgress|node.notConforming'
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Note : la sonde interroge l'API cloud (Internet sortant requis), pas un
#   équipement local ; l'adresse de l'hôte Centreon n'est pas utilisée.
#   Commande Centreon :
#   $USER1$/check_scale_fleet_conditions.sh
# =============================================================================
# NOTE SUR LES DONNÉES FLEET MANAGER :
#   L'API renvoie {"items":[...],"meta":{total}} ; la sonde pagine sur total.
#   Le champ "value" est une CHAÎNE ("true"/"false"), pas un booléen. Le
#   mapping de sévérité utilise severityLevel (INFO/NOTICE/WARNING/CRITICAL).
# =============================================================================

# ── Clé API Fleet Manager ──────────────────────────────────────────────────
# Renseigner ici la clé API (portail Fleet Manager -> Administration -> API Keys).
# ⚠️ Ne remplir la vraie clé QUE sur la copie déployée sur le poller ; garder un
#    placeholder dans la version versionnée (git) pour ne pas fuiter le secret.
CLE_API_FLEET="A_REMPLIR_CLE_API_FLEET"

readonly URL_DEFAUT="https://api.scalecomputing.com"
readonly MAX_DETAIL=25          # nb max de conditions listées dans la sortie détaillée
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    echo "Usage : $(basename "$0") [-U <url>] [-e <regex>] [-n] [-t <timeout>]"
    echo ""
    echo "  -U  URL de base de l'API Fleet Manager (défaut: ${URL_DEFAUT})"
    echo "  -e  Exclure les conditions dont le nom matche cette regex ERE"
    echo "  -n  Traiter aussi les conditions NOTICE (comme WARNING)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0")"
    echo "  $(basename "$0") -n -e 'updateInProgress'"
    echo ""
    echo "Prérequis : renseigner la variable CLE_API_FLEET en tête de sonde"
    echo ""
    echo "Mapping : CRITICAL -> CRITICAL, WARNING -> WARNING,"
    echo "          NOTICE -> WARNING si -n sinon ignoré, INFO -> ignoré"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Aucune condition WARNING/CRITICAL active sur la flotte"
    echo "  1 = WARNING  Au moins une condition WARNING (ou NOTICE avec -n) active"
    echo "  2 = CRITICAL Au moins une condition CRITICAL active"
    echo "  3 = UNKNOWN  API injoignable, clé absente/erronée, ou erreur inattendue"
    exit 0
}

# Traduit un code de sortie curl en message explicite (voir table de
# référence curl(1) - EXIT CODES). Ne couvre que les codes rencontrés en
# pratique sur nos sondes Scale ; les autres retombent sur un message générique.
traduire_erreur_curl() {
    local code=$1
    case $code in
        6)  echo "résolution DNS impossible (IP/nom invalide)" ;;
        7)  echo "connexion impossible (port fermé/service arrêté, OU machine injoignable/éteinte)" ;;
        28) echo "timeout, aucune réponse reçue dans le délai imparti (flux réseau fermé/filtré, congestion, ou hôte injoignable)" ;;
        35) echo "échec de négociation SSL/TLS" ;;
        52) echo "réponse vide du serveur (service planté en cours de traitement)" ;;
        56) echo "réception réseau échouée (connexion coupée en cours de transfert)" ;;
        *)  echo "erreur curl non répertoriée (voir man curl, EXIT CODES)" ;;
    esac
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
base_url="$URL_DEFAUT"
regex_exclusion=""
inclure_notice=0
timeout_api=10

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "U:e:nt:h" opt; do
    case $opt in
        U) base_url="${OPTARG%/}" ;;
        e) regex_exclusion="$OPTARG" ;;
        n) inclure_notice=1 ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des dépendances ───────────────────────────────────────────
if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - la commande jq est requise mais absente sur ce poller"
    exit $STATE_UNKNOWN
fi

# ── Vérification de la clé API ─────────────────────────────────────────────
if [[ -z "${CLE_API_FLEET:-}" || "$CLE_API_FLEET" == "A_REMPLIR_CLE_API_FLEET" ]]; then
    echo "UNKNOWN - Clé API Fleet non renseignée (variable CLE_API_FLEET en tête de sonde)"
    exit $STATE_UNKNOWN
fi

# ── Récupération paginée de toutes les conditions actives ─────────────────
# On ne garde que les conditions déclenchées (value == "true", chaîne).
toutes_conditions=""
offset=0
limit=200
total=-1

while (( total < 0 )) || (( offset < total )); do
    reponse=$(curl -s --max-time "$timeout_api" --connect-timeout 5 \
        --config <(option_curl header "api-key: ${CLE_API_FLEET}") \
        "${base_url}/api/v2/conditions?limit=${limit}&offset=${offset}" 2>/dev/null)
    curl_exit=$?

    if [[ $curl_exit -ne 0 || -z "$reponse" ]]; then
        detail_erreur=$(traduire_erreur_curl "$curl_exit")
        echo "UNKNOWN - API Fleet Manager injoignable sur ${base_url} (curl exit: ${curl_exit} - ${detail_erreur})"
        exit $STATE_UNKNOWN
    fi

    total=$(echo "$reponse" | jq -r '.meta.total // empty' 2>/dev/null)
    if [[ -z "$total" ]]; then
        echo "UNKNOWN - Réponse API Fleet Manager invalide (meta.total absent) — clé API erronée ?"
        exit $STATE_UNKNOWN
    fi

    lignes=$(echo "$reponse" | jq -r '
        .items[] | select(.value == "true") | [
            .severityLevel, (.cluster.name // "?"), .name, (.description // "")
        ] | @tsv' 2>/dev/null)
    [[ -n "$lignes" ]] && toutes_conditions+="${lignes}"$'\n'

    (( total == 0 )) && break
    offset=$(( offset + limit ))
done

# ── Analyse ────────────────────────────────────────────────────────────────
nb_critical=0; nb_warning=0
detail_crit=""; detail_warn=""
nb_crit_aff=0; nb_warn_aff=0
pire=$STATE_OK

while IFS=$'\t' read -r niveau cluster nom description; do
    [[ -z "$niveau" ]] && continue
    # Exclusion par regex sur le nom de la condition
    if [[ -n "$regex_exclusion" ]] && echo "$nom" | grep -qE "$regex_exclusion"; then
        continue
    fi

    case "$niveau" in
        EMERGENCY|ALERT|CRITICAL|ERROR)
            (( nb_critical++ )); pire=$STATE_CRITICAL
            (( nb_crit_aff < MAX_DETAIL )) && { detail_crit+="${cluster}(${nom}: ${description}) / "; (( nb_crit_aff++ )); } ;;
        WARNING)
            (( nb_warning++ )); (( pire < STATE_WARNING )) && pire=$STATE_WARNING
            (( nb_warn_aff < MAX_DETAIL )) && { detail_warn+="${cluster}(${nom}: ${description}) / "; (( nb_warn_aff++ )); } ;;
        NOTICE)
            if (( inclure_notice == 1 )); then
                (( nb_warning++ )); (( pire < STATE_WARNING )) && pire=$STATE_WARNING
                (( nb_warn_aff < MAX_DETAIL )) && { detail_warn+="${cluster}(${nom}: ${description}) [notice] / "; (( nb_warn_aff++ )); }
            fi ;;
        *) : ;;  # INFO et autres : ignorés
    esac
done <<< "$toutes_conditions"

(( nb_critical > nb_crit_aff )) && detail_crit+="(+$(( nb_critical - nb_crit_aff )) autres CRITICAL) "
(( nb_warning > nb_warn_aff )) && detail_warn+="(+$(( nb_warning - nb_warn_aff )) autres WARNING) "

# ── Sortie ─────────────────────────────────────────────────────────────────
perf="'critical'=${nb_critical};;;0 'warning'=${nb_warning};;;0"

if (( pire == STATE_CRITICAL )); then
    texte="CRITICAL - Flotte Scale : ${nb_critical} CRITICAL, ${nb_warning} WARNING -> ${detail_crit}${detail_warn}"; texte=${texte% / }
    echo "$(printf '%s' "$texte" | tr '|' '/') | ${perf}"
    exit $STATE_CRITICAL
elif (( pire == STATE_WARNING )); then
    texte="WARNING - Flotte Scale : ${nb_warning} WARNING -> ${detail_warn}"; texte=${texte% / }
    echo "$(printf '%s' "$texte" | tr '|' '/') | ${perf}"
    exit $STATE_WARNING
else
    echo "OK - Flotte Scale : aucune condition WARNING/CRITICAL active | ${perf}"
    exit $STATE_OK
fi
