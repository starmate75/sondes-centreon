#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_cluster.sh
# Description : Vérifie l'état global du cluster Scale Computing via API REST
#               (dernière tâche cluster non en erreur + nom et version HyperCore).
#               Le décompte des nœuds relève de check_scale_nodes.sh.
# Date        : 2026-12-23
# Version     : 3.4
# Usage       : ./check_scale_cluster.sh -H <ip_cluster> [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de l'état du cluster Scale :
#   ./check_scale_cluster.sh -H 10.172.120.69
#
#   Avec timeout personnalisé :
#   ./check_scale_cluster.sh -H 10.172.120.69 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_cluster.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_cluster]=/usr/lib/nagios/plugins/check_scale_cluster.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_cluster -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_cluster : /usr/lib/nagios/plugins/check_scale_cluster.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_cluster!$HOSTADDRESS$
#
# =============================================================================
# =============================================================================

readonly CREDS_FILE="/etc/centreon/scale_credentials.conf"
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

# ── Fonctions ──────────────────────────────────────────────────────────────

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    echo "Usage : $(basename "$0") -H <ip_cluster> [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du cluster Scale Computing (obligatoire)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -t 15"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Dernière tâche terminée, en cours ou jamais lancée"
    echo "  2 = CRITICAL Dernière tâche cluster en erreur"
    echo "  3 = UNKNOWN  API injoignable, credentials manquants, ou erreur inattendue"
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

# En cas d'erreur (session invalide, droits insuffisants, erreur serveur),
# l'API renvoie un objet {"error": "..."} au lieu du tableau attendu : sans
# ce contrôle, les filtres jq ne trouvent rien et la sonde conclut à tort à OK.
verifier_reponse_api() {
    local reponse=$1 cible=$2 endpoint=$3 erreur
    if ! command -v jq &>/dev/null; then
        echo "UNKNOWN - la commande jq est requise mais absente sur ce poller"
        exit $STATE_UNKNOWN
    fi
    jq -e 'type == "array"' <<< "$reponse" &>/dev/null && return 0
    erreur=$(jq -r 'if type == "object" then (.error // empty) else empty end' <<< "$reponse" 2>/dev/null)
    echo "UNKNOWN - Erreur de l'API Scale (${endpoint}) sur ${cible} : ${erreur:-réponse inattendue, ni tableau JSON ni objet error}"
    exit $STATE_UNKNOWN
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_cluster=""
timeout_api=10

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:t:h" opt; do
    case $opt in
        H) ip_cluster="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_cluster:-}" ]] && { echo "UNKNOWN - Adresse IP du cluster manquante (-H)"; exit $STATE_UNKNOWN; }

# ── Lecture des credentials depuis le fichier de configuration ────────────
if [[ ! -f "$CREDS_FILE" ]]; then
    echo "UNKNOWN - Fichier credentials Scale introuvable : $CREDS_FILE"
    exit $STATE_UNKNOWN
fi
source "$CREDS_FILE"

if [[ -z "${UTILISATEUR_SCALE:-}" || -z "${MOT_DE_PASSE_SCALE:-}" ]]; then
    echo "UNKNOWN - Variables UTILISATEUR_SCALE ou MOT_DE_PASSE_SCALE absentes dans $CREDS_FILE"
    exit $STATE_UNKNOWN
fi

# ── Appel API REST Scale ───────────────────────────────────────────────────
json=$(curl -s -k --max-time "$timeout_api" --connect-timeout 5 \
    --config <(option_curl user "${UTILISATEUR_SCALE}:${MOT_DE_PASSE_SCALE}") \
    "https://${ip_cluster}/rest/v1/Cluster" 2>/dev/null)
curl_exit=$?

if [[ $curl_exit -ne 0 || -z "$json" ]]; then
    detail_erreur=$(traduire_erreur_curl "$curl_exit")
    echo "UNKNOWN - API Scale injoignable sur ${ip_cluster} (curl exit: ${curl_exit} - ${detail_erreur})"
    exit $STATE_UNKNOWN
fi
verifier_reponse_api "$json" "${ip_cluster}" "Cluster"

# ── Analyse de la réponse ──────────────────────────────────────────────────
# Note : le nombre de nœuds n'est pas exposé au premier niveau de /Cluster
# (nodeUUIDs n'existe que dans latestTaskTag, avec une autre signification) ;
# la supervision des nœuds est assurée par check_scale_nodes.sh.
#
# latestTaskTag.state (TaskState) : UNINITIALIZED, QUEUED, RUNNING, COMPLETE
# ou ERROR. Seul ERROR est un défaut : QUEUED/RUNNING signifient qu'une tâche
# (snapshot, migration, réplication…) est en cours, UNINITIALIZED qu'aucune
# tâche n'a encore été lancée.
# Champs séparés par 0x1f : état, nom, version, progression, description.
infos=$(echo "$json" | jq -r '
    .[0] | [ (.latestTaskTag.state // ""), (.clusterName // ""), (.icosVersion // ""),
             (.latestTaskTag.progressPercent // "" | tostring),
             ([ (.latestTaskTag.formattedDescription // ""),
                ((.latestTaskTag.descriptionParameters // []) | map(tostring) | join(", ")) ]
              | map(select(length > 0)) | join(" : ")) ]
    | join("\u001f")
' 2>/dev/null)
IFS=$'\x1f' read -r state cluster_name version_hypercore progression description_tache <<< "$infos"

if [[ -z "$state" ]]; then
    echo "UNKNOWN - Réponse API invalide ou format inattendu depuis ${ip_cluster}"
    exit $STATE_UNKNOWN
fi

case "$state" in
    ERROR)
        echo "CRITICAL - Cluster ${cluster_name} (HyperCore ${version_hypercore}): dernière tâche en erreur${description_tache:+ (${description_tache})} | 'statut'=2;1;2;0;2"
        exit $STATE_CRITICAL
        ;;
    QUEUED|RUNNING)
        echo "OK - Cluster ${cluster_name} (HyperCore ${version_hypercore}): tâche en cours = ${state}${progression:+ ${progression}%}${description_tache:+ (${description_tache})} | 'statut'=0;1;2;0;2"
        exit $STATE_OK
        ;;
    COMPLETE|UNINITIALIZED)
        echo "OK - Cluster ${cluster_name} (HyperCore ${version_hypercore}): dernière tâche = ${state} | 'statut'=0;1;2;0;2"
        exit $STATE_OK
        ;;
    *)
        echo "UNKNOWN - Cluster ${cluster_name}: état de tâche inconnu du schéma API (${state}) | 'statut'=3;1;2;0;2"
        exit $STATE_UNKNOWN
        ;;
esac
