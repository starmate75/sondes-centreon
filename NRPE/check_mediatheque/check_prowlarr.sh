#!/usr/bin/env bash
# =============================================================================
# NOM         : check_prowlarr.sh
# DESCRIPTION : Surveille Prowlarr via son API REST : santé applicative et
#               indexeurs mis en quarantaine (429, timeout, authentification)
# USAGE       : check_prowlarr.sh -H <host> [-p <port>] [-k <api_key>]
#               [-w <warn_indexeurs_hs>] [-c <crit_indexeurs_hs>] [-t <timeout>]
#               [-R] [-i <minutes>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.5
# MODIF       : 1.5 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Quand un traqueur renvoie un 429 (quota dépassé), Prowlarr met l'indexeur
#   en quarantaine pendant une heure. Sonarr et Radarr cessent alors de le
#   consulter SANS lever d'alerte immédiate : les recherches ne renvoient plus
#   rien, en silence. Cette sonde rend cette quarantaine visible.
#
#   Prowlarr ne se répare pas seul, pour deux raisons distinctes :
#     • un enregistrement indexerStatus n'est purgé que par une requête RÉUSSIE
#       vers l'indexeur, or un indexeur en quarantaine n'est plus interrogé et
#       Prowlarr n'a pas de cycle RSS pour le réveiller : le statut survit donc
#       indéfiniment à la panne, jusqu'à un « Test All Indexers » manuel ;
#     • /health est un cache recalculé sur événement interne ou par la tâche
#       planifiée CheckHealth, soit toutes les 6 heures seulement.
#   Sans relance, l'alerte Centreon reste rouge longtemps après le retour à la
#   normale. La sonde rejoue donc ces deux actions natives quand elle détecte
#   une anomalie, puis relit l'état avant de conclure.
# =============================================================================
# CONFIGURATION : clé API via fichier (recommandé) ou option -k
#
#   sudo bash -c 'cat > /etc/centreon/supervision_arr.conf << EOF
#   # Clés API Prowlarr / Sonarr / Radarr / Authentik
#   PROWLARR_KEY="xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
#   EOF'
#   sudo chmod 640 /etc/centreon/supervision_arr.conf
#   sudo chown root:centreon-engine /etc/centreon/supervision_arr.conf
#
#   Clé API Prowlarr : Settings > General > Security > API Key
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification standard (alerte dès le premier indexeur en quarantaine) :
#   ./check_prowlarr.sh -H 192.0.2.198 -w 1 -c 2
#
#   Sans relance automatique des indexeurs :
#   ./check_prowlarr.sh -H 192.0.2.198 -w 1 -c 2 -R
#
#   Avec un anti-rebond d'une heure entre deux relances :
#   ./check_prowlarr.sh -H 192.0.2.198 -w 1 -c 2 -i 60
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_prowlarr.sh -H $HOSTADDRESS$ -p $_SERVICEPORT$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge l'API via le réseau, l'exécution depuis le
#   poller suffit. NRPE n'est utile que si l'API n'est pas joignable du poller.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_prowlarr]=/usr/lib/nagios/plugins/check_prowlarr.sh -H 127.0.0.1 -w $ARG1$ -c $ARG2$
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')
readonly PROGNAME="${0##*/}"
readonly CREDENTIALS_FILE="/etc/centreon/supervision_arr.conf"
readonly ETAT_DIR="/var/lib/centreon/centplugins"

# Valeurs par défaut
HOST=""
PORT=9696
API_KEY=""
WARN=1
CRIT=2
TIMEOUT=15
RELANCE=1
ANTI_REBOND=20

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

usage() {
    echo "Usage: ${PROGNAME} -H <host> [-p <port>] [-k <api_key>]"
    echo "       [-w <warn_indexeurs_hs>] [-c <crit_indexeurs_hs>] [-t <timeout>] [-R] [-i <minutes>] [-h]"
    echo ""
    echo "Options:"
    echo "  -H  Hôte Prowlarr (obligatoire)"
    echo "  -p  Port de l'API (défaut: ${PORT})"
    echo "  -k  Clé API (défaut: PROWLARR_KEY dans ${CREDENTIALS_FILE})"
    echo "  -w  Seuil WARNING indexeurs en quarantaine (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL indexeurs en quarantaine (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -R  Désactiver la relance automatique des indexeurs et de la santé"
    echo "  -i  Délai minimal en minutes entre deux relances d'indexeurs (défaut: ${ANTI_REBOND})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Chargement de la clé si fichier présent
if [[ -r "${CREDENTIALS_FILE}" ]]; then
    # shellcheck source=/dev/null
    source "${CREDENTIALS_FILE}"
    API_KEY="${PROWLARR_KEY:-}"
fi

while getopts "H:p:k:w:c:t:i:Rh" opt; do
    case "${opt}" in
        H) HOST="${OPTARG}" ;;
        p) PORT="${OPTARG}" ;;
        k) API_KEY="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        i) ANTI_REBOND="${OPTARG}" ;;
        R) RELANCE=0 ;;
        h) usage ;;
        *) usage ;;
    esac
done

if ! command -v curl &>/dev/null; then
    echo "UNKNOWN - Commande 'curl' introuvable"
    exit $UNKNOWN
fi

if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - Commande 'jq' introuvable"
    exit $UNKNOWN
fi

[[ -z "${HOST}"    ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }
[[ -z "${API_KEY}" ]] && { echo "UNKNOWN - Clé API absente (option -k ou PROWLARR_KEY dans ${CREDENTIALS_FILE})"; exit $UNKNOWN; }

readonly BASE_URL="http://${HOST}:${PORT}/api/v1"

# Le témoin d'anti-rebond doit survivre entre deux exécutions de la sonde
if [[ -w "${ETAT_DIR}" ]]; then
    readonly ETAT_FICHIER="${ETAT_DIR}/check_prowlarr_${HOST}.relance"
else
    readonly ETAT_FICHIER="/tmp/check_prowlarr_${HOST}.relance"
fi

interroger() {
    curl -sS -m "${TIMEOUT}" --config <(option_curl header "X-Api-Key: ${API_KEY}") "${BASE_URL}/$1" 2>/dev/null
}

# Vrai si aucune relance d'indexeurs n'a eu lieu depuis ANTI_REBOND minutes.
# Sans ce garde-fou, un traqueur durablement injoignable serait retesté à chaque
# check et l'escalade exponentielle de Prowlarr allongerait sa quarantaine.
relance_autorisee() {
    [[ "${RELANCE}" -eq 1 ]] || return 1
    [[ -f "${ETAT_FICHIER}" ]] || return 0
    local precedent
    precedent=$(cat "${ETAT_FICHIER}" 2>/dev/null)
    [[ "${precedent}" =~ ^[0-9]+$ ]] || return 0
    (( $(date +%s) - precedent >= ANTI_REBOND * 60 ))
}

# Rejoue le bouton « Test All Indexers » : la requête réussie purge
# l'enregistrement indexerStatus, seul moyen de sortir de la quarantaine.
tester_indexeurs() {
    curl -sS -m "$(( TIMEOUT * 2 ))" -X POST \
        --config <(option_curl header "X-Api-Key: ${API_KEY}") -H "Content-Type: application/json" \
        -d '{}' "${BASE_URL}/indexer/testall" &>/dev/null
    date +%s > "${ETAT_FICHIER}" 2>/dev/null
}

# Force le recalcul de /health, sinon figé jusqu'à la tâche planifiée (6 h).
# Purement local : aucune requête n'est émise vers les traqueurs.
rafraichir_sante() {
    local id etat
    id=$(curl -sS -m "${TIMEOUT}" -X POST \
        --config <(option_curl header "X-Api-Key: ${API_KEY}") -H "Content-Type: application/json" \
        -d '{"name":"CheckHealth"}' "${BASE_URL}/command" 2>/dev/null | jq -r '.id // empty' 2>/dev/null)
    [[ -z "${id}" ]] && return 1
    for _ in $(seq 1 15); do
        etat=$(interroger "command/${id}" | jq -r '.status // empty' 2>/dev/null)
        [[ "${etat}" == "completed" || "${etat}" == "failed" ]] && return 0
        sleep 0.4
    done
    return 1
}

# Renseigne SANTE, STATUTS, INDEXEURS et les compteurs dérivés.
# NB_HS ne retient que les quarantaines encore actives : un enregistrement dont
# disabledTill est dépassé n'est plus un blocage, seulement une trace d'échec.
collecter() {
    SANTE=$(interroger "health")
    STATUTS=$(interroger "indexerstatus")
    INDEXEURS=$(interroger "indexer")

    NB_ALERTES=$(echo "${SANTE}" | jq 'length' 2>/dev/null)
    NB_ERREURS=$(echo "${SANTE}" | jq '[.[] | select(.type=="error")] | length' 2>/dev/null)
    NB_INDEX_SANTE=$(echo "${SANTE}" | jq '[.[] | select((.source // "") | test("Indexer"))] | length' 2>/dev/null)
    NB_ACTIFS=$(echo "${INDEXEURS}" | jq '[.[] | select(.enable==true)] | length' 2>/dev/null)
    NB_TRACES=$(echo "${STATUTS}" | jq 'length' 2>/dev/null)
    # TZ=UTC : jq 1.6 (Debian 12) décale fromdateiso8601 d'une heure en heure d'été
    NB_HS=$(echo "${STATUTS}" | TZ=UTC jq '
        def ts: sub("\\.[0-9]+";"") | sub("Z$";"") + "Z" | fromdateiso8601;
        [.[] | select((.disabledTill // "") != "" and ((.disabledTill|ts) > now))] | length' 2>/dev/null)

    [[ -z "${NB_ALERTES}"     ]] && NB_ALERTES=0
    [[ -z "${NB_ERREURS}"     ]] && NB_ERREURS=0
    [[ -z "${NB_INDEX_SANTE}" ]] && NB_INDEX_SANTE=0
    [[ -z "${NB_ACTIFS}"      ]] && NB_ACTIFS=0
    [[ -z "${NB_TRACES}"      ]] && NB_TRACES=0
    [[ -z "${NB_HS}"          ]] && NB_HS=0
}

# Le code HTTP distingue un service injoignable d'une clé refusée : sans cette
# distinction, une mauvaise clé ferait chercher une panne réseau inexistante.
CODE_HTTP=$(curl -sS -m "${TIMEOUT}" -o /dev/null --config <(option_curl header "X-Api-Key: ${API_KEY}") \
    -w '%{http_code}' "${BASE_URL}/health" 2>/dev/null)

case "${CODE_HTTP}" in
    200)      : ;;
    401|403)  echo "UNKNOWN - Clé API refusée par Prowlarr (HTTP ${CODE_HTTP})"; exit $UNKNOWN ;;
    000|"")   echo "CRITICAL - Prowlarr injoignable sur ${HOST}:${PORT}"; exit $CRITICAL ;;
    *)        echo "CRITICAL - Prowlarr répond HTTP ${CODE_HTTP} sur ${HOST}:${PORT}"; exit $CRITICAL ;;
esac

collecter

if ! echo "${SANTE}" | jq -e . &>/dev/null; then
    echo "UNKNOWN - Réponse illisible de Prowlarr"
    exit $UNKNOWN
fi
if ! echo "${INDEXEURS}" | jq -e 'type == "array"' &>/dev/null; then
    echo "UNKNOWN - Liste des indexeurs de Prowlarr illisible"
    exit $UNKNOWN
fi

# Relance : le test des indexeurs ne part que si l'un d'eux est réellement en
# cause, le rafraîchissement de la santé dès qu'une alerte traîne (il est gratuit).
RELANCE_FAITE=""
if [[ "${RELANCE}" -eq 1 ]] && { [[ "${NB_ALERTES}" -gt 0 ]] || [[ "${NB_TRACES}" -gt 0 ]]; }; then
    if [[ "${NB_HS}" -gt 0 ]] || [[ "${NB_TRACES}" -gt 0 ]] || [[ "${NB_INDEX_SANTE}" -gt 0 ]]; then
        if relance_autorisee; then
            tester_indexeurs
            RELANCE_FAITE=" (après test des indexeurs)"
        fi
    fi
    rafraichir_sante && [[ -z "${RELANCE_FAITE}" ]] && RELANCE_FAITE=" (après rafraîchissement)"
    collecter
fi

# Noms des indexeurs en quarantaine pour que l'alerte soit exploitable telle quelle
DETAILS=""
if [[ "${NB_HS}" -gt 0 ]]; then
    DETAILS=$(echo "${STATUTS}" | TZ=UTC jq -r --argjson idx "${INDEXEURS}" '
        def ts: sub("\\.[0-9]+";"") | sub("Z$";"") + "Z" | fromdateiso8601;
        [.[] | select((.disabledTill // "") != "" and ((.disabledTill|ts) > now))
             | .indexerId as $i | (($idx[] | select(.id==$i) | .name) // ("id " + ($i|tostring)))]
        | join(", ")' 2>/dev/null)
fi
MESSAGES=$(echo "${SANTE}" | jq -r '[.[] | .message] | join(" / ")' 2>/dev/null)

PERFDATA="'indexeurs_hs'=${NB_HS};${WARN};${CRIT};0 'indexeurs_actifs'=${NB_ACTIFS} 'indexeurs_traces_echec'=${NB_TRACES} 'alertes_sante'=${NB_ALERTES} 'alertes_erreur'=${NB_ERREURS}"

if [[ "${NB_HS}" -ge "${CRIT}" ]] || [[ "${NB_ERREURS}" -gt 0 ]]; then
    if [[ "${NB_HS}" -gt 0 ]]; then
        SORTIE="CRITICAL - ${NB_HS}/${NB_ACTIFS} indexeur(s) en quarantaine${RELANCE_FAITE} : ${DETAILS}"
    else
        SORTIE="CRITICAL - ${NB_ERREURS} alerte(s) de santé en erreur${RELANCE_FAITE} : ${MESSAGES}"
    fi
    echo "$(echo "${SORTIE}" | cut -c1-300) | ${PERFDATA}"
    exit $CRITICAL
elif [[ "${NB_HS}" -ge "${WARN}" ]] || [[ "${NB_ALERTES}" -gt 0 ]]; then
    if [[ "${NB_HS}" -gt 0 ]]; then
        SORTIE="WARNING - ${NB_HS}/${NB_ACTIFS} indexeur(s) en quarantaine${RELANCE_FAITE} : ${DETAILS}"
    else
        SORTIE="WARNING - ${NB_ALERTES} alerte(s) de santé${RELANCE_FAITE} : ${MESSAGES}"
    fi
    echo "$(echo "${SORTIE}" | cut -c1-300) | ${PERFDATA}"
    exit $WARNING
elif [[ "${NB_ACTIFS}" -eq 0 ]]; then
    echo "WARNING - Aucun indexeur actif dans Prowlarr | ${PERFDATA}"
    exit $WARNING
else
    echo "OK - ${NB_ACTIFS} indexeur(s) actif(s), aucun en quarantaine, aucune alerte${RELANCE_FAITE} | ${PERFDATA}"
    exit $OK
fi
