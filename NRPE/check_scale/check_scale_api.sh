#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_api.sh
# Description : Vérifie la disponibilité et le temps de réponse de l'API REST
#               d'un nœud ou cluster Scale Computing (GET /rest/v1/ping,
#               réponse {"status": …}). Donne un service « API Scale »
#               explicite et un graphe de latence : les autres sondes passent
#               en UNKNOWN quand l'API ne répond pas, sans le dire aussi
#               clairement. Le ping est authentifié comme les autres appels,
#               ce qui valide aussi les credentials.
# Date        : 2026-12-23
# Version     : 1.1
# Usage       : ./check_scale_api.sh -H <ip> [-w <s>] [-c <s>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (2 s / 5 s) :
#   ./check_scale_api.sh -H 10.172.120.69
#
#   Seuils plus stricts :
#   ./check_scale_api.sh -H 10.172.120.69 -w 1 -c 3
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_api.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_api]=/usr/lib/nagios/plugins/check_scale_api.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_api -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_api : /usr/lib/nagios/plugins/check_scale_api.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_api!$HOSTADDRESS$
#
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

afficher_aide() {
    echo "Usage : $(basename "$0") -H <ip> [-w <s>] [-c <s>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du nœud ou du cluster Scale Computing (obligatoire)"
    echo "  -w  Temps de réponse déclenchant le WARNING, en secondes (défaut: 2)"
    echo "  -c  Temps de réponse déclenchant le CRITICAL, en secondes (défaut: 5)"
    echo "  -t  Timeout de l'appel en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -w 1 -c 3"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       API joignable, réponse valide sous -w secondes"
    echo "  1 = WARNING  Réponse plus lente que -w secondes"
    echo "  2 = CRITICAL API injoignable, code HTTP en erreur, credentials refusés, ou réponse plus lente que -c"
    echo "  3 = UNKNOWN  Credentials manquants ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_scale=""
timeout_api=10
seuil_warning=2
seuil_critique=5

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:w:c:t:h" opt; do
    case $opt in
        H) ip_scale="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_scale:-}" ]] && { echo "UNKNOWN - Adresse IP manquante (-H)"; exit $STATE_UNKNOWN; }
[[ "$seuil_warning" =~ ^[0-9]+$ && "$seuil_critique" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Seuils -w/-c non entiers"; exit $STATE_UNKNOWN; }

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

# ── Appel /ping ────────────────────────────────────────────────────────────
# /ping renvoie un objet (et non un tableau) : appel direct, avec code HTTP
# et durée totale en fin de sortie. LC_ALL=C : time_total au point décimal.
reponse=$(LC_ALL=C curl -s -k --max-time "$timeout_api" --connect-timeout 5 \
    --config <(option_curl user "${UTILISATEUR_SCALE}:${MOT_DE_PASSE_SCALE}") \
    -w '\n%{http_code} %{time_total}' \
    "https://${ip_scale}/rest/v1/ping" 2>/dev/null)
code_curl=$?

if [[ $code_curl -ne 0 ]]; then
    echo "CRITICAL - API Scale injoignable sur ${ip_scale} (curl exit: ${code_curl} - $(traduire_erreur_curl "$code_curl"))"
    exit $STATE_CRITICAL
fi

read -r code_http duree <<< "$(tail -n1 <<< "$reponse")"
corps=$(sed '$d' <<< "$reponse")
# Durée en millisecondes, sans flottant bash
duree_ms=$(LC_ALL=C awk -v d="$duree" 'BEGIN { printf "%d", d * 1000 }')
perfdata="'temps_reponse'=${duree_ms}ms;$(( seuil_warning * 1000 ));$(( seuil_critique * 1000 ));0"

if [[ "$code_http" == "401" || "$code_http" == "403" ]]; then
    echo "CRITICAL - API Scale sur ${ip_scale} : credentials refusés (HTTP ${code_http}) | ${perfdata}"
    exit $STATE_CRITICAL
fi
if [[ "$code_http" != "200" ]]; then
    erreur=$(jq -r '.error? // empty' <<< "$corps" 2>/dev/null)
    echo "CRITICAL - API Scale sur ${ip_scale} : HTTP ${code_http}${erreur:+ (${erreur})} | ${perfdata}"
    exit $STATE_CRITICAL
fi

statut=$(jq -r '.status? // empty' <<< "$corps" 2>/dev/null)
if [[ -z "$statut" ]]; then
    echo "CRITICAL - API Scale sur ${ip_scale} : réponse /ping inattendue (pas de champ status) | ${perfdata}"
    exit $STATE_CRITICAL
fi

message="API Scale sur ${ip_scale} : statut « ${statut} », réponse en ${duree_ms} ms"
if (( duree_ms >= seuil_critique * 1000 )); then
    echo "CRITICAL - ${message} | ${perfdata}"; exit $STATE_CRITICAL
elif (( duree_ms >= seuil_warning * 1000 )); then
    echo "WARNING - ${message} | ${perfdata}"; exit $STATE_WARNING
fi
echo "OK - ${message} | ${perfdata}"
exit $STATE_OK
