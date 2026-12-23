#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_rpmdb.sh
# Description : Supervise l'intégrité de la base RPM du système d'exploitation
#               sous-jacent des nœuds Scale Computing. Repose sur le champ
#               "value" de l'API /rest/v1/Condition
#               (condition.distro.rpmDB.corrupted et
#               condition.distro.rpmDB.verificationFailed) — contrairement
#               au champ "isOK", qui n'indique que la validité du polling
#               interne et non l'état du défaut.
#               L'API renvoyant tout le cluster, seul le nœud interrogé (-H =
#               IP LAN ou backplane) est évalué ; avec l'IP du cluster, tous
#               les nœuds le sont, et la sortie nomme le nœud en défaut.
# Date        : 2026-12-23
# Version     : 1.6
# Usage       : ./check_scale_rpmdb.sh -H <ip_noeud> [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut :
#   ./check_scale_rpmdb.sh -H 10.172.120.69
#
#   Avec timeout personnalisé :
#   ./check_scale_rpmdb.sh -H 10.172.120.69 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_rpmdb.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_rpmdb]=/usr/lib/nagios/plugins/check_scale_rpmdb.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_rpmdb -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_rpmdb : /usr/lib/nagios/plugins/check_scale_rpmdb.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_rpmdb!$HOSTADDRESS$
#
# =============================================================================
# NOTE SUR LE MAPPING DE GRAVITÉ :
#   rpmDB.corrupted -> CRITICAL (corruption avérée de la base)
#   rpmDB.verificationFailed -> WARNING (échec de vérification, à surveiller)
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
    echo "  -H  Adresse IP du nœud Scale Computing (obligatoire)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -t 15"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Mapping de gravité : rpmDB.corrupted -> CRITICAL"
    echo "                     rpmDB.verificationFailed -> WARNING"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Base RPM système saine"
    echo "  1 = WARNING  Échec de vérification de la base RPM"
    echo "  2 = CRITICAL Base RPM corrompue"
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
#
# /rest/v1/Condition renvoie les conditions de TOUS les nœuds du cluster :
# si -H est l'IP LAN ou backplane d'un nœud, seul ce nœud est évalué ;
# sinon (IP du cluster) tous les nœuds le sont.
#
# Une ligne par condition déclenchée : état<US>ip<US>nom<US>description
# (séparateur 0x1f).
resultat=$(echo "$json" | jq -r --arg ip "$ip_noeud" '
    [.[] | select(.name == "condition.distro.rpmDB.corrupted" or .name == "condition.distro.rpmDB.verificationFailed")] as $toutes |
    if ($toutes | length) == 0 then "ERREUR_AUCUNE_CONDITION"
    else
        (if any($toutes[]; .nodeLANIP == $ip or .nodeBackplaneIP == $ip)
         then [ $toutes[] | select(.nodeLANIP == $ip or .nodeBackplaneIP == $ip) ]
         else $toutes end)[]
        | if .isOK == false then "NON_FIABLE\u001f" + .name + "@" + (.nodeLANIP // "?") else (select(.value == true)
        | [ (if .name == "condition.distro.rpmDB.corrupted" then "CRITICAL" else "WARNING" end),
            (.nodeLANIP // $ip), .name, .description ]
        | join("\u001f")
    ) end
    end
' 2>/dev/null)

if [[ $? -ne 0 ]]; then
    echo "UNKNOWN - Réponse API illisible (JSON invalide) sur ${ip_noeud}"
    exit $STATE_UNKNOWN
fi

non_fiables=$(grep '^NON_FIABLE' <<< "$resultat" | cut -d$'\x1f' -f2 | paste -sd, -)
resultat=$(grep -v '^NON_FIABLE' <<< "$resultat")

if [[ "$resultat" == "ERREUR_AUCUNE_CONDITION" ]]; then
    echo "UNKNOWN - Aucune condition rpmDB trouvée dans la réponse API de ${ip_noeud}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" && -n "$non_fiables" ]]; then
    echo "UNKNOWN - État non vérifiable sur ${ip_noeud} : condition(s) non fiable(s) côté Scale (isOK=false) : ${non_fiables}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" ]]; then
    echo "OK - Base RPM système saine sur ${ip_noeud}"
    exit $STATE_OK
fi

etat_final="WARNING"
code_final=$STATE_WARNING
details=()
while IFS=$'\x1f' read -r etat ip nom description; do
    [[ "$etat" == "CRITICAL" ]] && { etat_final="CRITICAL"; code_final=$STATE_CRITICAL; }
    details+=("nœud ${ip} - ${nom}: ${description}")
done <<< "$resultat"
liste_defauts=$(printf '%s / ' "${details[@]}")

echo "${etat_final} - Base RPM système en défaut : ${liste_defauts% / }"
exit $code_final
