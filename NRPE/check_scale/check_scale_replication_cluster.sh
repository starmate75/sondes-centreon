#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_replication_cluster.sh
# Description : Supervise l'état des connexions de réplication entre clusters
#               Scale Computing (endpoint RemoteClusterConnection). Remonte
#               CRITICAL si une connexion distante est DISCONNECTED ou dans un
#               état inconnu, WARNING si elle est en transition, si le cluster
#               distant n'accepte plus de réplication supplémentaire
#               (replicationOK = false) ou si aucune connexion n'est configurée.
# Date        : 2026-12-23
# Version     : 2.4
# Usage       : ./check_scale_replication_cluster.sh -H <ip_cluster> [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de la réplication inter-clusters :
#   ./check_scale_replication_cluster.sh -H 10.172.120.69
#
#   Avec timeout personnalisé :
#   ./check_scale_replication_cluster.sh -H 10.172.120.69 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_replication_cluster.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_replication_cluster]=/usr/lib/nagios/plugins/check_scale_replication_cluster.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_replication_cluster -a $HOSTADDRESS$
# =============================================================================

readonly CREDS_FILE="/etc/centreon/scale_credentials.conf"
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
    echo "  0 = OK       Toutes les connexions sont ESTABLISHED et acceptent la réplication"
    echo "  1 = WARNING  Connexion en transition, distant saturé (replicationOK=false), ou aucune connexion"
    echo "  2 = CRITICAL Au moins une connexion DISCONNECTED ou dans un état inconnu"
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
    "https://${ip_cluster}/rest/v1/RemoteClusterConnection" 2>/dev/null)
curl_exit=$?

if [[ $curl_exit -ne 0 || -z "$json" ]]; then
    detail_erreur=$(traduire_erreur_curl "$curl_exit")
    echo "UNKNOWN - API Scale injoignable sur ${ip_cluster} (curl exit: ${curl_exit} - ${detail_erreur})"
    exit $STATE_UNKNOWN
fi
verifier_reponse_api "$json" "${ip_cluster}" "RemoteClusterConnection"

# ── Analyse de la réponse ──────────────────────────────────────────────────
nb_connexions=$(echo "$json" | jq 'length' 2>/dev/null)
if [[ -z "$nb_connexions" || "$nb_connexions" == "null" ]]; then
    echo "UNKNOWN - Réponse API illisible depuis ${ip_cluster}"
    exit $STATE_UNKNOWN
fi
if [[ "$nb_connexions" -eq 0 ]]; then
    echo "WARNING - Aucune connexion de réplication cluster trouvée sur ${ip_cluster}"
    exit $STATE_WARNING
fi

# connectionStatus (RemoteClusterConnectionStatus) porte l'état du lien :
#   ESTABLISHED                     → connecté
#   INITIALIZING, UPDATING, DELETING → transitoire → WARNING
#   DISCONNECTED, UNKNOWN, autre    → CRITICAL
# replicationOK indique seulement si le cluster distant peut accepter du
# travail de réplication SUPPLÉMENTAIRE : false sur un lien établi → WARNING.
etat_global=$STATE_OK
nb_defaut=0
message_sortie=""

while IFS=$'\x1f' read -r nom_cluster_distant etat_replication etat_connexion; do
    [[ -z "$nom_cluster_distant$etat_connexion" ]] && continue
    case "$etat_connexion" in
        ESTABLISHED)
            if [[ "$etat_replication" == "true" ]]; then
                message_sortie+="$nom_cluster_distant: connexion ESTABLISHED / "
            else
                ((nb_defaut++))
                (( etat_global < STATE_WARNING )) && etat_global=$STATE_WARNING
                message_sortie+="$nom_cluster_distant: connexion ESTABLISHED mais le cluster distant n'accepte plus de réplication supplémentaire (replicationOK=false) / "
            fi
            ;;
        INITIALIZING|UPDATING|DELETING)
            ((nb_defaut++))
            (( etat_global < STATE_WARNING )) && etat_global=$STATE_WARNING
            message_sortie+="$nom_cluster_distant: connexion en transition (${etat_connexion}) / "
            ;;
        *)
            ((nb_defaut++))
            etat_global=$STATE_CRITICAL
            message_sortie+="$nom_cluster_distant: connexion ${etat_connexion:-absente} / "
            ;;
    esac
done < <(echo "$json" | jq -r '.[] | [ (.remoteClusterInfo.clusterName // "cluster distant inconnu"), (.replicationOK | tostring), (.connectionStatus // "") ] | join("\u001f")' 2>/dev/null)

perfdata="'critique'=${nb_defaut};0;0;0;${nb_connexions}"
case $etat_global in
    2) echo "CRITICAL - ${message_sortie% / } | ${perfdata}"; exit $STATE_CRITICAL ;;
    1) echo "WARNING - ${message_sortie% / } | ${perfdata}"; exit $STATE_WARNING ;;
    *) echo "OK - ${message_sortie% / } | ${perfdata}"; exit $STATE_OK ;;
esac
