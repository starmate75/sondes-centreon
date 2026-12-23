#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_fleet_capacite.sh
# Description : Vigie de capacité de la flotte Scale Computing via l'API cloud
#               SC//Fleet Manager. En une exécution, évalue le taux de stockage
#               de chaque cluster contre des seuils. Perfdata AGRÉGÉE par défaut
#               (max/moyenne/compteurs) pour tenir à l'échelle de centaines de
#               clusters ; perfdata PAR cluster en option (-p, à réserver à un
#               sous-ensemble via -T). Préoccupation « planification capacité »,
#               distincte de la disponibilité et des conditions/alertes.
# Date        : 2026-12-23
# Version     : 1.5
# Usage       : ./check_scale_fleet_capacite.sh [-U <url>] [-w <pct>] [-c <pct>] [-T <tag>] [-p] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Capacité stockage sur toute la flotte (seuils par défaut 85/95) :
#   ./check_scale_fleet_capacite.sh
#
#   Perfdata par cluster, restreint à un sous-ensemble (recommandé avec -p) :
#   ./check_scale_fleet_capacite.sh -T production -p
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Note : la sonde interroge l'API cloud (Internet sortant requis), pas un
#   équipement local ; l'adresse de l'hôte Centreon n'est pas utilisée.
#   Commande Centreon :
#   $USER1$/check_scale_fleet_capacite.sh
# =============================================================================

# ── Clé API Fleet Manager ──────────────────────────────────────────────────
# Renseigner ici la clé API (portail Fleet Manager -> Administration -> API Keys).
# ⚠️ Ne remplir la vraie clé QUE sur la copie déployée sur le poller ; garder un
#    placeholder dans la version versionnée (git) pour ne pas fuiter le secret.
CLE_API_FLEET="A_REMPLIR_CLE_API_FLEET"

readonly URL_DEFAUT="https://api.scalecomputing.com"
readonly SEUIL_WARNING_DEFAUT=85
readonly SEUIL_CRITIQUE_DEFAUT=95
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
    echo "Usage : $(basename "$0") [-U <url>] [-w <pct>] [-c <pct>] [-T <tag>] [-p] [-t <timeout>]"
    echo ""
    echo "  -U  URL de base de l'API Fleet Manager (défaut: ${URL_DEFAUT})"
    echo "  -w  Seuil WARNING de stockage en % (défaut: ${SEUIL_WARNING_DEFAUT})"
    echo "  -c  Seuil CRITICAL de stockage en % (défaut: ${SEUIL_CRITIQUE_DEFAUT})"
    echo "  -T  Ne superviser que les clusters portant ce tag (ex: production)"
    echo "  -p  Émettre une perfdata de stockage PAR cluster (à réserver à un"
    echo "      sous-ensemble via -T ; ne pas activer sur des centaines de clusters)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0")"
    echo "  $(basename "$0") -T production -p"
    echo ""
    echo "Prérequis : renseigner la variable CLE_API_FLEET en tête de sonde"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Tous les clusters sous le seuil WARNING de stockage"
    echo "  1 = WARNING  Cluster(s) au-delà du seuil WARNING"
    echo "  2 = CRITICAL Cluster(s) au-delà du seuil CRITICAL"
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
seuil_warning="$SEUIL_WARNING_DEFAUT"
seuil_critique="$SEUIL_CRITIQUE_DEFAUT"
filtre_tag=""
perf_par_cluster=0
timeout_api=10

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "U:w:c:T:pt:h" opt; do
    case $opt in
        U) base_url="${OPTARG%/}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
        T) filtre_tag="$OPTARG" ;;
        p) perf_par_cluster=1 ;;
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
        .items[] | [.name, (.storagePercent | (tonumber? // "null") | if type == "number" then floor else . end | tostring), .onlineStatus, (.tags // "")] | @tsv' 2>/dev/null)
    [[ -n "$lignes" ]] && tous_clusters+="${lignes}"$'\n'
    (( total == 0 )) && break
    offset=$(( offset + limit ))
done

# ── Analyse ────────────────────────────────────────────────────────────────
nb_total=0; nb_warning=0; nb_critical=0
detail=""; detail_affiches=0; detail_overflow=0
perfdata=""
somme=0; maxi=0
pire=$STATE_OK

# Ajoute un cluster à la sortie détaillée, dans la limite de MAX_DETAIL
ajouter_detail() {
    if (( detail_affiches < MAX_DETAIL )); then
        detail+="$1"; (( detail_affiches++ ))
    else
        (( detail_overflow++ ))
    fi
}

while IFS=$'\t' read -r nom storage online tags; do
    [[ -z "$nom" ]] && continue
    if [[ -n "$filtre_tag" && "$tags" != *"$filtre_tag"* ]]; then continue; fi
    # On ignore les clusters offline (donnée de stockage non fiable) et non numériques
    [[ "$online" != "online" ]] && continue
    [[ "$storage" =~ ^[0-9]+$ ]] || continue

    (( nb_total++ ))
    (( somme += storage ))
    (( storage > maxi )) && maxi=$storage
    if (( perf_par_cluster == 1 )); then
        label=$(echo "$nom" | tr -cd '[:alnum:]_-')
        perfdata+="'${label}_stockage'=${storage}%;${seuil_warning};${seuil_critique};0;100 "
    fi

    if (( storage >= seuil_critique )); then
        (( nb_critical++ )); ajouter_detail "${nom}(${storage}% CRIT) / "; pire=$STATE_CRITICAL
    elif (( storage >= seuil_warning )); then
        (( nb_warning++ )); ajouter_detail "${nom}(${storage}% WARN) / "
        (( pire < STATE_WARNING )) && pire=$STATE_WARNING
    fi
done <<< "$tous_clusters"

# ── Sortie ─────────────────────────────────────────────────────────────────
if (( nb_total == 0 )); then
    echo "UNKNOWN - Aucun cluster online exploitable retourné par Fleet Manager${filtre_tag:+ pour le tag ${filtre_tag}}"
    exit $STATE_UNKNOWN
fi

moyenne=$(( somme / nb_total ))
etendue="${nb_total} cluster(s)"
[[ -n "$filtre_tag" ]] && etendue+=" [tag=${filtre_tag}]"
(( detail_overflow > 0 )) && detail+="(+${detail_overflow} autres)"

# Perfdata agrégée (scale à tout volume) ; par-cluster ajoutée si -p
perf="'clusters_total'=${nb_total};;;0 'clusters_warn'=${nb_warning};;;0 'clusters_crit'=${nb_critical};;;0 'stockage_max'=${maxi}%;${seuil_warning};${seuil_critique};0;100 'stockage_moyen'=${moyenne}%;;;0;100"
[[ -n "$perfdata" ]] && perf+=" ${perfdata% }"

if (( pire == STATE_CRITICAL )); then
    echo "CRITICAL - ${etendue} : ${nb_critical} au-delà de ${seuil_critique}%, ${nb_warning} au-delà de ${seuil_warning}% (max ${maxi}%, moy ${moyenne}%) -> ${detail% / } | ${perf}"
    exit $STATE_CRITICAL
elif (( pire == STATE_WARNING )); then
    echo "WARNING - ${etendue} : ${nb_warning} au-delà de ${seuil_warning}% (max ${maxi}%, moy ${moyenne}%) -> ${detail% / } | ${perf}"
    exit $STATE_WARNING
else
    echo "OK - ${etendue} : stockage sous ${seuil_warning}% partout (max ${maxi}%, moy ${moyenne}%) | ${perf}"
    exit $STATE_OK
fi
