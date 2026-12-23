#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_conditions.sh
# Description : Filet de sécurité : remonte toutes les conditions Scale
#               Computing déclenchées (/rest/v1/Condition, value = true),
#               quel que soit leur nom, selon la gravité fournie par l'API
#               (Condition.severity) :
#                 EMERGENCY, ALERT, CRITICAL, ERROR → CRITICAL
#                 WARNING                          → WARNING
#                 NOTICE, INFO, DEBUG              → ignorées
#               Couvre les conditions sans sonde dédiée (y compris celles
#               qu'ajoute une nouvelle version d'HyperCore). Équivalent local
#               de check_scale_fleet_conditions.sh, sans dépendance au cloud.
#               Les conditions isOK = false sont écartées (le schéma impose
#               d'ignorer leur value). -e exclut par expression régulière les
#               conditions déjà couvertes par une sonde dédiée ; par défaut
#               condition.support.required, traitée par check_scale_support.sh
#               (qui en corrèle la cause).
#               /Condition renvoie tout le cluster : si -H est l'IP LAN ou
#               backplane d'un nœud, seules ses conditions et celles de
#               portée cluster (sans nœud) sont évaluées.
# Date        : 2026-12-23
# Version     : 1.3
# Usage       : ./check_scale_conditions.sh -H <ip_noeud> [-e <regex>] [-v] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification par défaut (support.required exclue) :
#   ./check_scale_conditions.sh -H 10.172.120.69
#
#   Toutes les conditions, support.required comprise (interfaceDown est de
#   gravité NOTICE, donc ignorée dans tous les cas) :
#   ./check_scale_conditions.sh -H 10.172.120.69 -e ''
#
#   Conditions visibles dans l'interface HC3 seulement :
#   ./check_scale_conditions.sh -H 10.172.120.69 -v
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_conditions.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_conditions]=/usr/lib/nagios/plugins/check_scale_conditions.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_conditions -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_conditions : /usr/lib/nagios/plugins/check_scale_conditions.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_conditions!$HOSTADDRESS$
#
# =============================================================================

readonly CREDS_FILE="/etc/centreon/scale_credentials.conf"
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3
readonly EXCLUSION_DEFAUT='^condition\.support\.required$'

# ── Fonctions ──────────────────────────────────────────────────────────────

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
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

# Appelle GET /rest/v1/<endpoint> sur <ip> et range la réponse dans la
# variable nommée en 3e argument (pas de $(…) : un exit dans un sous-shell
# ne terminerait pas la sonde).
appeler_api() {
    local ip=$1 endpoint=$2 reponse code_curl
    reponse=$(curl -s -k --max-time "$timeout_api" --connect-timeout 5 \
        --config <(option_curl user "${UTILISATEUR_SCALE}:${MOT_DE_PASSE_SCALE}") \
        "https://${ip}/rest/v1/${endpoint}" 2>/dev/null)
    code_curl=$?
    if [[ $code_curl -ne 0 || -z "$reponse" ]]; then
        echo "UNKNOWN - API Scale (${endpoint}) injoignable sur ${ip} (curl exit: ${code_curl} - $(traduire_erreur_curl "$code_curl"))"
        exit $STATE_UNKNOWN
    fi
    verifier_reponse_api "$reponse" "$ip" "$endpoint"
    printf -v "$3" '%s' "$reponse"
}

afficher_aide() {
    echo "Usage : $(basename "$0") -H <ip_noeud> [-e <regex>] [-v] [-t <timeout>]"
    echo ""
    echo "  -H  IP LAN ou backplane d'un nœud (ce nœud + portée cluster), ou IP du cluster (tout) — obligatoire"
    echo "  -e  Conditions exclues : expression régulière jq appliquée au nom"
    echo "      (défaut: ${EXCLUSION_DEFAUT} ; -e '' pour tout remonter)"
    echo "  -v  Conditions visibles dans l'interface seulement (userVisible = true)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -e 'support\\.required|interfaceDown'"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Aucune condition déclenchée de gravité WARNING ou plus"
    echo "  1 = WARNING  Au moins une condition de gravité WARNING"
    echo "  2 = CRITICAL Au moins une condition de gravité ERROR, CRITICAL, ALERT ou EMERGENCY"
    echo "  3 = UNKNOWN  API injoignable, expression -e invalide, credentials manquants, ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_noeud=""
timeout_api=10
exclusion="$EXCLUSION_DEFAUT"
visibles_seulement=false

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:e:vt:h" opt; do
    case $opt in
        H) ip_noeud="$OPTARG" ;;
        e) exclusion="$OPTARG" ;;
        v) visibles_seulement=true ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_noeud:-}" ]] && { echo "UNKNOWN - Adresse IP du nœud manquante (-H)"; exit $STATE_UNKNOWN; }
if [[ -n "$exclusion" ]] && ! jq -n --arg re "$exclusion" '"x" | test($re)' &>/dev/null; then
    echo "UNKNOWN - Expression régulière -e invalide : ${exclusion}"
    exit $STATE_UNKNOWN
fi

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
appeler_api "$ip_noeud" "Condition" json

# ── Analyse ────────────────────────────────────────────────────────────────
# Une ligne par condition retenue (dédoublonnée par nom et nœud) :
# état (1/2)<US>IP du nœud ("cluster" si sans nœud)<US>nom<US>gravité<US>description.
resultat=$(echo "$json" | jq -r --arg ip "$ip_noeud" --arg exclusion "$exclusion" --argjson visibles "$visibles_seulement" '
    (if any(.[]; .nodeLANIP == $ip or .nodeBackplaneIP == $ip)
     then [ .[] | select(.nodeLANIP == $ip or .nodeBackplaneIP == $ip or (.nodeUUID // "") == "") ]
     else . end)
    | [ .[]
        | select(.value == true and .isOK != false)
        | select(($visibles | not) or .userVisible == true)
        | select($exclusion == "" or (.name | test($exclusion) | not))
        | (if (.severity // "") | IN("EMERGENCY", "ALERT", "CRITICAL", "ERROR") then 2
           elif .severity == "WARNING" then 1 else 0 end) as $etat
        | select($etat > 0)
        | { etat: $etat, ip: (if (.nodeUUID // "") == "" then "cluster" else (.nodeLANIP // "?") end),
            nom: (.name | sub("^condition\\."; "")), gravite: .severity, description: (.description // "") } ]
    | unique_by([.ip, .nom]) | sort_by(-.etat, .ip, .nom)[]
    | [ (.etat | tostring), .ip, .nom, .gravite, .description ] | join("\u001f")
' 2>/dev/null)

if [[ $? -ne 0 ]]; then
    echo "UNKNOWN - Réponse API illisible sur ${ip_noeud}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" ]]; then
    echo "OK - Aucune condition déclenchée de gravité WARNING ou plus (vu depuis ${ip_noeud}) | 'conditions_critiques'=0;;;0 'conditions_warning'=0;;;0"
    exit $STATE_OK
fi

etat_final=$STATE_OK
nb_critiques=0
nb_warning=0
details=""
while IFS=$'\x1f' read -r etat ip nom gravite description; do
    if (( etat == 2 )); then (( nb_critiques++ )); else (( nb_warning++ )); fi
    (( etat > etat_final )) && etat_final=$etat
    details+="${ip} ${nom} [${gravite}]${description:+ : ${description}} / "
done <<< "$resultat"

perfdata="'conditions_critiques'=${nb_critiques};;;0 'conditions_warning'=${nb_warning};;;0"
case $etat_final in
    2) echo "CRITICAL - $(( nb_critiques + nb_warning )) condition(s) déclenchée(s) : ${details% / } | ${perfdata}" ;;
    *) echo "WARNING - ${nb_warning} condition(s) déclenchée(s) : ${details% / } | ${perfdata}" ;;
esac
exit $etat_final
