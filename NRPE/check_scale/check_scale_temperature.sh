#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_temperature.sh
# Description : Supervise les alertes de température matérielle des nœuds
#               Scale Computing (température système globale et température
#               par emplacement disque). Repose sur le champ "value" de
#               l'API /rest/v1/Condition (condition.system.temperature* et
#               condition.slot.X.temperature*) — contrairement au champ
#               "isOK", qui n'indique que la validité du polling interne et
#               non l'état du défaut.
# Date        : 2026-12-23
# Version     : 2.5
# Usage       : ./check_scale_temperature.sh -H <ip_noeud> [-t <timeout>]
# =============================================================================
# NOTE IMPORTANTE : l'API /rest/v1/Condition renvoie l'état de TOUT le
# cluster, pas seulement du nœud interrogé — chaque nœud a sa propre entrée
# pour un même nom de condition (ex: condition.system.temperatureWarning
# apparaît une fois par nœud, avec un nodeUUID/nodeLANIP différent). Un seul
# appel (contre n'importe quel nœud joignable) suffit donc à surveiller la
# température de tout le cluster. v2.0 ajoute le nodeLANIP dans le message
# de sortie pour identifier précisément quel nœud est en défaut (v1.0 ne le
# précisait pas, ambigu dès que plus d'un nœud existe).
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut :
#   ./check_scale_temperature.sh -H 10.172.120.69
#
#   Avec timeout personnalisé :
#   ./check_scale_temperature.sh -H 10.172.120.69 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_temperature.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_temperature]=/usr/lib/nagios/plugins/check_scale_temperature.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_temperature -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_temperature : /usr/lib/nagios/plugins/check_scale_temperature.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_temperature!$HOSTADDRESS$
#
# =============================================================================
# NOTE SUR LE MAPPING DE GRAVITÉ :
#   *.temperatureCritical -> CRITICAL, *.temperatureWarning -> WARNING
#   (cohérent avec la sévérité que l'API Scale attribue elle-même à ces
#   deux conditions).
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
    echo "Usage : $(basename "$0") -H <ip_noeud> [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP d'un nœud du cluster Scale Computing (obligatoire)"
    echo "      Un seul nœud suffit : l'API renvoie l'état de tout le cluster."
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
    echo "  0 = OK       Température matérielle normale sur tous les nœuds"
    echo "  1 = WARNING  Température en approche du seuil recommandé"
    echo "  2 = CRITICAL Température au-delà du seuil recommandé"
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
ip_noeud=""
timeout_api=10

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:t:h" opt; do
    case $opt in
        H) ip_noeud="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_noeud:-}" ]] && { echo "UNKNOWN - Adresse IP du nœud manquante (-H)"; exit $STATE_UNKNOWN; }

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
# Un seul nœud suffit : l'API renvoie l'état de tout le cluster (voir NOTE en en-tête).
json=$(curl -s -k --max-time "$timeout_api" --connect-timeout 5 \
    --config <(option_curl user "${UTILISATEUR_SCALE}:${MOT_DE_PASSE_SCALE}") \
    "https://${ip_noeud}/rest/v1/Condition" 2>/dev/null)
curl_exit=$?

if [[ $curl_exit -ne 0 || -z "$json" ]]; then
    detail_erreur=$(traduire_erreur_curl "$curl_exit")
    echo "UNKNOWN - API Scale injoignable sur ${ip_noeud} (curl exit: ${curl_exit} - ${detail_erreur})"
    exit $STATE_UNKNOWN
fi
verifier_reponse_api "$json" "${ip_noeud}" "Condition"

# ── Analyse de la réponse ──────────────────────────────────────────────────
# Le champ "value" indique l'état réel de la condition (true = déclenchée).
# Si "isOK" vaut false (condition expirée ou dernier polling en échec), le
# schéma impose d'ignorer "value" : la condition est écartée et, faute d'autre
# défaut, la sonde répond UNKNOWN plutôt qu'un OK non vérifié.
# Chaque nœud du cluster a
# sa propre entrée pour un même nom de condition : on inclut donc nodeLANIP
# dans la sortie pour identifier précisément le nœud concerné.
resultat=$(echo "$json" | jq -r '
    [.[] | select(.name | test("^condition\\.(system|slot\\.[0-9]+)\\.temperature(Critical|Warning)$"))] as $conditions |
    if ($conditions | length) == 0 then
        "ERREUR_AUCUNE_CONDITION"
    else
        $conditions[] | if .isOK == false then "NON_FIABLE\u001f" + .name + "@" + (.nodeLANIP // "?") else (select(.value == true) |
        (if (.name | test("Critical$")) then "CRITICAL" else "WARNING" end) + "|" + .nodeLANIP + "|" + .name + "|" + .description
    ) end
    end
' 2>/dev/null)

non_fiables=$(grep '^NON_FIABLE' <<< "$resultat" | cut -d$'\x1f' -f2 | paste -sd, -)
resultat=$(grep -v '^NON_FIABLE' <<< "$resultat")

if [[ "$resultat" == "ERREUR_AUCUNE_CONDITION" ]]; then
    echo "UNKNOWN - Aucune condition de température trouvée dans la réponse API de ${ip_noeud}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" && -n "$non_fiables" ]]; then
    echo "UNKNOWN - État non vérifiable sur ${ip_noeud} : condition(s) non fiable(s) côté Scale (isOK=false) : ${non_fiables}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" ]]; then
    echo "OK - Température matérielle normale sur tous les nœuds du cluster (vu depuis ${ip_noeud})"
    exit $STATE_OK
fi

etat_final="WARNING"
code_final=$STATE_WARNING
if echo "$resultat" | grep -q "^CRITICAL|"; then
    etat_final="CRITICAL"
    code_final=$STATE_CRITICAL
fi

liste_defauts=$(echo "$resultat" | awk -F'|' '{print $2 " - " $3 ": " $4}' | paste -sd $'\x1f' - | sed 's/\x1f/ \/ /g')

echo "${etat_final} - Température matérielle en défaut : ${liste_defauts}"
exit $code_final
