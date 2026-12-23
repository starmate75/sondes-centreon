#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_ram.sh
# Description : Supervise l'utilisation mémoire moyenne du cluster Scale
#               Computing. Le pourcentage réel est recalculé à partir de
#               totalMemUsageBytes / memSize (moyenne pondérée sur tous les
#               nœuds), car le champ "memUsagePercentage" renvoyé par l'API
#               ne correspond PAS au pourcentage affiché dans l'interface
#               web HC3.
# Date        : 2026-12-23
# Version     : 3.4
# Usage       : ./check_scale_ram.sh -H <ip_cluster> [-w <warn>] [-c <crit>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification mémoire avec seuils par défaut :
#   ./check_scale_ram.sh -H 10.172.120.69
#
#   Avec seuils personnalisés :
#   ./check_scale_ram.sh -H 10.172.120.69 -w 75 -c 90 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_ram.sh -H $HOSTADDRESS$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_ram]=/usr/lib/nagios/plugins/check_scale_ram.sh -H $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_ram -a $HOSTADDRESS$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
# =============================================================================

readonly CREDS_FILE="/etc/centreon/scale_credentials.conf"
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

# printf "%.2f" et bc exigent le point décimal : en locale française, printf
# écrit une virgule, bc échoue et la sonde répond OK quel que soit le seuil.
export LC_ALL=C

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    echo "Usage : $(basename "$0") -H <ip_cluster> [-w <warn>] [-c <crit>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du cluster Scale Computing (obligatoire)"
    echo "  -w  Seuil WARNING mémoire en % (défaut: 80)"
    echo "  -c  Seuil CRITICAL mémoire en % (défaut: 90)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -w 75 -c 90 -t 15"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Mémoire dans les seuils"
    echo "  1 = WARNING  Mémoire au-dessus du seuil WARNING"
    echo "  2 = CRITICAL Mémoire au-dessus du seuil CRITICAL"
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
seuil_warning=80
seuil_critique=90
timeout_api=10

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:w:c:t:h" opt; do
    case $opt in
        H) ip_cluster="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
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
    "https://${ip_cluster}/rest/v1/Node" 2>/dev/null)
curl_exit=$?

if [[ $curl_exit -ne 0 || -z "$json" ]]; then
    detail_erreur=$(traduire_erreur_curl "$curl_exit")
    echo "UNKNOWN - API Scale injoignable sur ${ip_cluster} (curl exit: ${curl_exit} - ${detail_erreur})"
    exit $STATE_UNKNOWN
fi
verifier_reponse_api "$json" "${ip_cluster}" "Node"

# ── Analyse de la réponse ──────────────────────────────────────────────────
# IMPORTANT : le champ "memUsagePercentage" renvoyé par l'API ne correspond
# PAS au pourcentage affiché dans l'interface web HC3. On recalcule le
# pourcentage réel à partir de totalMemUsageBytes / memSize, en sommant
# sur tous les nœuds pour obtenir une moyenne pondérée correcte sur le cluster.
moyenne_memoire=$(echo "$json" | jq '(([.[].totalMemUsageBytes] | add) / ([.[].memSize] | add)) * 100' 2>/dev/null)
if [[ -z "$moyenne_memoire" || "$moyenne_memoire" == "null" ]]; then
    echo "UNKNOWN - Impossible de lire la valeur mémoire depuis l'API de ${ip_cluster}"
    exit $STATE_UNKNOWN
fi
pourcentage_memoire=$(printf "%.2f" "$moyenne_memoire")

if LC_ALL=C awk -v a="$pourcentage_memoire" -v b="$seuil_critique" 'BEGIN { exit !(a + 0 >= b + 0) }'; then
    echo "CRITICAL - RAM ${pourcentage_memoire}% sur ${ip_cluster} | 'memoire'=${pourcentage_memoire}%;${seuil_warning};${seuil_critique};0;100"
    exit $STATE_CRITICAL
elif LC_ALL=C awk -v a="$pourcentage_memoire" -v b="$seuil_warning" 'BEGIN { exit !(a + 0 >= b + 0) }'; then
    echo "WARNING - RAM ${pourcentage_memoire}% sur ${ip_cluster} | 'memoire'=${pourcentage_memoire}%;${seuil_warning};${seuil_critique};0;100"
    exit $STATE_WARNING
else
    echo "OK - RAM ${pourcentage_memoire}% sur ${ip_cluster} | 'memoire'=${pourcentage_memoire}%;${seuil_warning};${seuil_critique};0;100"
    exit $STATE_OK
fi
