#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_fleet_disponibilite.sh
# Description : Vigie de disponibilité de la flotte Scale Computing via l'API
#               cloud SC//Fleet Manager. En une exécution, remonte les clusters
#               hors ligne (onlineStatus != online -> CRITICAL) et ceux qui ne
#               remontent plus au cloud depuis trop longtemps (lastCheckin ->
#               WARNING). Signal de disponibilité pur, sans recouvrement avec
#               les conditions/alertes (check_scale_fleet_conditions.sh) ni la
#               capacité (check_scale_fleet_capacite.sh).
# Date        : 2026-12-23
# Version     : 1.5
# Usage       : ./check_scale_fleet_disponibilite.sh [-U <url>] [-A <min>] [-T <tag>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vigie de disponibilité sur toute la flotte (aucun argument requis) :
#   ./check_scale_fleet_disponibilite.sh
#
#   Restreint à la production, remontée cloud tolérée jusqu'à 20 min :
#   ./check_scale_fleet_disponibilite.sh -T production -A 20
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Note : la sonde interroge l'API cloud (Internet sortant requis), pas un
#   équipement local ; l'adresse de l'hôte Centreon n'est pas utilisée.
#   Commande Centreon :
#   $USER1$/check_scale_fleet_disponibilite.sh
# =============================================================================

# ── Clé API Fleet Manager ──────────────────────────────────────────────────
# Renseigner ici la clé API (portail Fleet Manager -> Administration -> API Keys).
# ⚠️ Ne remplir la vraie clé QUE sur la copie déployée sur le poller ; garder un
#    placeholder dans la version versionnée (git) pour ne pas fuiter le secret.
CLE_API_FLEET="A_REMPLIR_CLE_API_FLEET"

readonly URL_DEFAUT="https://api.scalecomputing.com"
readonly AGE_DEFAUT_MIN=30
readonly MAX_DETAIL=25          # nb max de clusters listés dans la sortie détaillée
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
    echo "Usage : $(basename "$0") [-U <url>] [-A <min>] [-T <tag>] [-t <timeout>]"
    echo ""
    echo "  -U  URL de base de l'API Fleet Manager (défaut: ${URL_DEFAUT})"
    echo "  -A  Âge max de la dernière remontée cloud en minutes -> WARNING (défaut: ${AGE_DEFAUT_MIN})"
    echo "  -T  Ne superviser que les clusters portant ce tag (ex: production)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0")"
    echo "  $(basename "$0") -T production -A 20"
    echo ""
    echo "Prérequis : renseigner la variable CLE_API_FLEET en tête de sonde"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Tous les clusters online et remontent au cloud"
    echo "  1 = WARNING  Cluster(s) sans remontée cloud depuis > ${AGE_DEFAUT_MIN}min"
    echo "  2 = CRITICAL Cluster(s) offline"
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
age_max_min="$AGE_DEFAUT_MIN"
filtre_tag=""
timeout_api=10

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "U:A:T:t:h" opt; do
    case $opt in
        U) base_url="${OPTARG%/}" ;;
        A) age_max_min="$OPTARG" ;;
        T) filtre_tag="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérifications préalables ───────────────────────────────────────────────
if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - la commande jq est requise mais absente sur ce poller"
    exit $STATE_UNKNOWN
fi
if [[ -z "${CLE_API_FLEET:-}" || "$CLE_API_FLEET" == "A_REMPLIR_CLE_API_FLEET" ]]; then
    echo "UNKNOWN - Clé API Fleet non renseignée (variable CLE_API_FLEET en tête de sonde)"
    exit $STATE_UNKNOWN
fi

# ── Récupération paginée de tous les clusters ──────────────────────────────
tous_clusters=""
offset=0
limit=200
total=-1

while (( total < 0 )) || (( offset < total )); do
    reponse=$(curl -s --max-time "$timeout_api" --connect-timeout 5 \
        --config <(option_curl header "api-key: ${CLE_API_FLEET}") \
        "${base_url}/api/v2/clusters?limit=${limit}&offset=${offset}" 2>/dev/null)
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
        .items[] | [.name, .onlineStatus, (.lastCheckin // ""), (.tags // "")] | map(tostring) | join("\u001f")' 2>/dev/null)
    [[ -n "$lignes" ]] && tous_clusters+="${lignes}"$'\n'
    (( total == 0 )) && break
    offset=$(( offset + limit ))
done

# ── Analyse ────────────────────────────────────────────────────────────────
nb_total=0; nb_offline=0; nb_stale=0
detail_offline=""; detail_stale=""
nb_off_aff=0; nb_stale_aff=0
pire=$STATE_OK
maintenant=$(date +%s)

while IFS=$'\x1f' read -r nom online checkin tags; do
    [[ -z "$nom" ]] && continue
    if [[ -n "$filtre_tag" && "$tags" != *"$filtre_tag"* ]]; then continue; fi
    (( nb_total++ ))

    if [[ "$online" != "online" ]]; then
        (( nb_offline++ )); pire=$STATE_CRITICAL
        (( nb_off_aff < MAX_DETAIL )) && { detail_offline+="${nom}(${online}) / "; (( nb_off_aff++ )); }
        continue
    fi
    if [[ -n "$checkin" ]]; then
        checkin_epoch=$(date -d "$checkin" +%s 2>/dev/null)
        if [[ -n "$checkin_epoch" ]]; then
            age_min=$(( (maintenant - checkin_epoch) / 60 ))
            if (( age_min > age_max_min )); then
                (( nb_stale++ )); (( pire < STATE_WARNING )) && pire=$STATE_WARNING
                (( nb_stale_aff < MAX_DETAIL )) && { detail_stale+="${nom}(${age_min}min) / "; (( nb_stale_aff++ )); }
            fi
        fi
    fi
done <<< "$tous_clusters"

(( nb_offline > nb_off_aff )) && detail_offline+="(+$(( nb_offline - nb_off_aff )) autres offline) "
(( nb_stale > nb_stale_aff )) && detail_stale+="(+$(( nb_stale - nb_stale_aff )) autres stale) "

# ── Sortie ─────────────────────────────────────────────────────────────────
if (( nb_total == 0 )); then
    echo "UNKNOWN - Aucun cluster retourné par Fleet Manager${filtre_tag:+ pour le tag ${filtre_tag}}"
    exit $STATE_UNKNOWN
fi

etendue="${nb_total} cluster(s)"
[[ -n "$filtre_tag" ]] && etendue+=" [tag=${filtre_tag}]"
perf="'clusters_total'=${nb_total};;;0 'offline'=${nb_offline};;;0 'stale'=${nb_stale};;;0"

if (( pire == STATE_CRITICAL )); then
    echo "CRITICAL - ${etendue} : ${nb_offline} offline, ${nb_stale} sans remontée >${age_max_min}min -> ${detail_offline}${detail_stale}| ${perf}"
    exit $STATE_CRITICAL
elif (( pire == STATE_WARNING )); then
    echo "WARNING - ${etendue} : ${nb_stale} cluster(s) sans remontée cloud >${age_max_min}min -> ${detail_stale}| ${perf}"
    exit $STATE_WARNING
else
    echo "OK - ${etendue} : tous online et à jour de remontée cloud | ${perf}"
    exit $STATE_OK
fi
