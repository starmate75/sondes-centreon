#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_quorum.sh
# Description : Vérifie les contraintes structurelles de quorum/haute
#               disponibilité du cluster Scale Computing. Il n'existe pas de
#               condition Scale littéralement nommée "quorum" — les
#               mécanismes de consensus internes (Zookeeper) ne remontent que
#               des conditions DEBUG non destinées à l'utilisateur. Les deux
#               signaux utilisateur les plus proches sont
#               condition.clusterConstraint.invalidTwoNode (cluster à 2
#               nœuds, sans mécanisme de départage en cas de coupure) et
#               condition.clusterConstraint.invalidClusterState (état
#               structurel invalide). Repose sur le champ "value" de l'API
#               /rest/v1/Condition — contrairement au champ "isOK", qui
#               n'indique que la validité du polling interne et non l'état
#               du défaut.
# Date        : 2026-12-23
# Version     : 4.5
# Usage       : ./check_scale_quorum.sh -H <ip_cluster> [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification du quorum du cluster :
#   ./check_scale_quorum.sh -H 10.172.120.69
#
#   Avec timeout personnalisé :
#   ./check_scale_quorum.sh -H 10.172.120.69 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_quorum.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_quorum]=/usr/lib/nagios/plugins/check_scale_quorum.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_quorum -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_quorum : /usr/lib/nagios/plugins/check_scale_quorum.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_quorum!$HOSTADDRESS$
#
# =============================================================================
# NOTE SUR LE MAPPING DE GRAVITÉ :
#   clusterConstraint.invalidTwoNode -> CRITICAL (sévérité API native)
#   clusterConstraint.invalidClusterState -> WARNING (sévérité API native)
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
    echo "  0 = OK       Aucune contrainte de quorum/HA détectée"
    echo "  1 = WARNING  État structurel du cluster invalide (invalidClusterState)"
    echo "  2 = CRITICAL Cluster à 2 nœuds sans mécanisme de départage (invalidTwoNode)"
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

# ── Vérification des dépendances ───────────────────────────────────────────
if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - la commande jq est requise mais absente sur ce poller"
    exit $STATE_UNKNOWN
fi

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
    "https://${ip_cluster}/rest/v1/Condition" 2>/dev/null)
curl_exit=$?

if [[ $curl_exit -ne 0 || -z "$json" ]]; then
    detail_erreur=$(traduire_erreur_curl "$curl_exit")
    echo "UNKNOWN - API Scale injoignable sur ${ip_cluster} (curl exit: ${curl_exit} - ${detail_erreur})"
    exit $STATE_UNKNOWN
fi
verifier_reponse_api "$json" "${ip_cluster}" "Condition"

# ── Analyse de la réponse ──────────────────────────────────────────────────
# Le champ "value" indique l'état réel de la condition (true = déclenchée).
# Si "isOK" vaut false (condition expirée ou dernier polling en échec), le
# schéma impose d'ignorer "value" : la condition est écartée et, faute d'autre
# défaut, la sonde répond UNKNOWN plutôt qu'un OK non vérifié.
# Condition de cluster recopiée sur chaque nœud : une copie non fiable (nœud
# éteint, par exemple) n'est retenue que si aucune copie fiable n'existe.
# On ne garde qu'une seule
# occurrence par nom (ces conditions sont dupliquées par nœud, mais reflètent
# un état de cluster partagé).
resultat=$(echo "$json" | jq -r '
    [.[] | select(.name == "condition.clusterConstraint.invalidTwoNode" or .name == "condition.clusterConstraint.invalidClusterState")] as $conditions |
    if ($conditions | length) == 0 then
        "ERREUR_AUCUNE_CONDITION"
    else
        $conditions[] | . as $c | if .isOK == false and ([ $conditions[] | select(.name == $c.name and .isOK != false) ] | length) == 0 then "NON_FIABLE\u001f" + .name + "@" + (.nodeLANIP // "?") else (select(.value == true and .isOK != false) | .name + ": " + .description
    ) end
    end
' 2>/dev/null | sort -u)

non_fiables=$(grep '^NON_FIABLE' <<< "$resultat" | cut -d$'\x1f' -f2 | paste -sd, -)
resultat=$(grep -v '^NON_FIABLE' <<< "$resultat")

if [[ "$resultat" == "ERREUR_AUCUNE_CONDITION" ]]; then
    echo "UNKNOWN - Aucune condition clusterConstraint trouvée dans la réponse API de ${ip_cluster}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" && -n "$non_fiables" ]]; then
    echo "UNKNOWN - État non vérifiable sur ${ip_cluster} : condition(s) non fiable(s) côté Scale (isOK=false) : ${non_fiables}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" ]]; then
    echo "OK - Aucune contrainte de quorum/HA détectée sur ${ip_cluster}"
    exit $STATE_OK
fi

etat_final="WARNING"
code_final=$STATE_WARNING
if echo "$resultat" | grep -q "^condition.clusterConstraint.invalidTwoNode:"; then
    etat_final="CRITICAL"
    code_final=$STATE_CRITICAL
fi

liste_defauts=$(echo "$resultat" | paste -sd $'\x1f' - | sed 's/\x1f/ \/ /g')
echo "${etat_final} - Contrainte de quorum/HA détectée sur ${ip_cluster} : ${liste_defauts}"
exit $code_final
