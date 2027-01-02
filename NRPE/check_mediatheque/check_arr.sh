#!/usr/bin/env bash
# =============================================================================
# NOM         : check_arr.sh
# DESCRIPTION : Surveille Sonarr ou Radarr via leur API REST : alertes de santé
#               applicative, téléchargements bloqués et espace libre des
#               dossiers racine
# USAGE       : check_arr.sh -H <host> -a <sonarr|radarr> [-p <port>] [-k <api_key>]
#               [-w <warn_alertes>] [-c <crit_alertes>] [-d <Go_libres_mini>]
#               [-t <timeout>] [-R] [-i <minutes>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.5
# MODIF       : 1.5 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Sonarr et Radarr tiennent leur propre diagnostic (/health) : indexeur
#   injoignable, application liée inaccessible, client de téléchargement en
#   erreur, dossier racine manquant. Rien ne le remonte hors de leur interface.
#   La sonde relaie ce diagnostic, y ajoute les téléchargements bloqués — qui
#   restent en file indéfiniment sans intervention — et l'espace disque.
#
#   Ce diagnostic ne se répare pas seul : /health est un cache recalculé sur
#   événement interne ou par la tâche planifiée CheckHealth, soit toutes les
#   6 heures, et un enregistrement indexerStatus n'est purgé que par une requête
#   réussie vers l'indexeur concerné. Une alerte survit donc longtemps au retour
#   à la normale, jusqu'à un « Test All Indexers » manuel. La sonde rejoue ces
#   deux actions natives quand elle détecte une anomalie, puis relit l'état.
# =============================================================================
# CONFIGURATION : clés API via fichier (recommandé) ou option -k
#
#   sudo bash -c 'cat > /etc/centreon/supervision_arr.conf << EOF
#   # Clés API Prowlarr / Sonarr / Radarr / Authentik
#   SONARR_KEY="xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
#   RADARR_KEY="xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
#   EOF'
#   sudo chmod 640 /etc/centreon/supervision_arr.conf
#   sudo chown root:centreon-engine /etc/centreon/supervision_arr.conf
#
#   Clé API : Settings > General > Security > API Key (dans chaque application)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Sonarr (port par défaut 8989) :
#   ./check_arr.sh -H 192.0.2.198 -a sonarr -w 1 -c 2
#
#   Radarr en paquet SynoCommunity (port 8310, pas 7878) :
#   ./check_arr.sh -H 192.0.2.198 -a radarr -p 8310 -w 1 -c 2
#
#   Avec seuil d'espace disque à 50 Go :
#   ./check_arr.sh -H 192.0.2.198 -a sonarr -d 50 -w 1 -c 2
#
#   Sans relance automatique des indexeurs :
#   ./check_arr.sh -H 192.0.2.198 -a sonarr -w 1 -c 2 -R
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_arr.sh -H $HOSTADDRESS$ -a $_SERVICEAPPLICATION$ -p $_SERVICEPORT$ -d $_SERVICEDISQUE$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_arr]=/usr/lib/nagios/plugins/check_arr.sh -H 127.0.0.1 -a $ARG1$ -p $ARG2$ -w $ARG3$ -c $ARG4$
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
APPLICATION=""
PORT=""
API_KEY=""
WARN=1
CRIT=2
DISQUE_MINI=20
TIMEOUT=15
RELANCE=1
ANTI_REBOND=20

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

usage() {
    echo "Usage: ${PROGNAME} -H <host> -a <sonarr|radarr> [-p <port>] [-k <api_key>]"
    echo "       [-w <warn_alertes>] [-c <crit_alertes>] [-d <Go_libres_mini>] [-t <timeout>] [-R] [-i <minutes>] [-h]"
    echo ""
    echo "Options:"
    echo "  -H  Hôte de l'application (obligatoire)"
    echo "  -a  Application : sonarr ou radarr (obligatoire)"
    echo "  -p  Port de l'API (défaut: 8989 pour sonarr, 8310 pour radarr)"
    echo "  -k  Clé API (défaut: SONARR_KEY/RADARR_KEY dans ${CREDENTIALS_FILE})"
    echo "  -w  Seuil WARNING nombre d'alertes de santé (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL nombre d'alertes de santé (défaut: ${CRIT})"
    echo "  -d  Espace libre minimal en Go sur les dossiers racine (défaut: ${DISQUE_MINI})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -R  Désactiver la relance automatique des indexeurs et de la santé"
    echo "  -i  Délai minimal en minutes entre deux relances d'indexeurs (défaut: ${ANTI_REBOND})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "H:a:p:k:w:c:d:t:i:Rh" opt; do
    case "${opt}" in
        H) HOST="${OPTARG}" ;;
        a) APPLICATION="${OPTARG}" ;;
        p) PORT="${OPTARG}" ;;
        k) API_KEY="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        d) DISQUE_MINI="${OPTARG}" ;;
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

[[ -z "${HOST}" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }

case "${APPLICATION}" in
    sonarr) VAR_CLE="SONARR_KEY"; [[ -z "${PORT}" ]] && PORT=8989 ;;
    radarr) VAR_CLE="RADARR_KEY"; [[ -z "${PORT}" ]] && PORT=8310 ;;
    *)      echo "UNKNOWN - Application invalide (-a sonarr|radarr)"; exit $UNKNOWN ;;
esac

# Chargement de la clé si non fournie en option
if [[ -z "${API_KEY}" ]] && [[ -r "${CREDENTIALS_FILE}" ]]; then
    # shellcheck source=/dev/null
    source "${CREDENTIALS_FILE}"
    API_KEY="${!VAR_CLE}"
fi
[[ -z "${API_KEY}" ]] && { echo "UNKNOWN - Clé API absente (option -k ou ${VAR_CLE} dans ${CREDENTIALS_FILE})"; exit $UNKNOWN; }

readonly BASE_URL="http://${HOST}:${PORT}/api/v3"

# Le témoin d'anti-rebond doit survivre entre deux exécutions de la sonde
if [[ -w "${ETAT_DIR}" ]]; then
    readonly ETAT_FICHIER="${ETAT_DIR}/check_arr_${APPLICATION}_${HOST}.relance"
else
    readonly ETAT_FICHIER="/tmp/check_arr_${APPLICATION}_${HOST}.relance"
fi

interroger() {
    curl -sS -m "${TIMEOUT}" --config <(option_curl header "X-Api-Key: ${API_KEY}") "${BASE_URL}/$1" 2>/dev/null
}

# Vrai si aucune relance d'indexeurs n'a eu lieu depuis ANTI_REBOND minutes.
# Sans ce garde-fou, un traqueur durablement injoignable serait retesté à chaque
# check et l'escalade exponentielle de l'application allongerait sa quarantaine.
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

# Renseigne SANTE, STATUTS et les compteurs dérivés.
# NB_HS ne retient que les quarantaines encore actives : un enregistrement dont
# disabledTill est dépassé n'est plus un blocage, seulement une trace d'échec.
collecter() {
    SANTE=$(interroger "health")
    STATUTS=$(interroger "indexerstatus")

    NB_ALERTES=$(echo "${SANTE}" | jq 'length' 2>/dev/null)
    NB_ERREURS=$(echo "${SANTE}" | jq '[.[] | select(.type=="error")] | length' 2>/dev/null)
    NB_INDEX_SANTE=$(echo "${SANTE}" | jq '[.[] | select((.source // "") | test("Indexer"))] | length' 2>/dev/null)
    NB_TRACES=$(echo "${STATUTS}" | jq 'length' 2>/dev/null)
    # TZ=UTC : jq 1.6 (Debian 12) décale fromdateiso8601 d'une heure en heure d'été
    NB_HS=$(echo "${STATUTS}" | TZ=UTC jq '
        def ts: sub("\\.[0-9]+";"") | sub("Z$";"") + "Z" | fromdateiso8601;
        [.[] | select((.disabledTill // "") != "" and ((.disabledTill|ts) > now))] | length' 2>/dev/null)

    [[ -z "${NB_ALERTES}"     ]] && NB_ALERTES=0
    [[ -z "${NB_ERREURS}"     ]] && NB_ERREURS=0
    [[ -z "${NB_INDEX_SANTE}" ]] && NB_INDEX_SANTE=0
    [[ -z "${NB_TRACES}"      ]] && NB_TRACES=0
    [[ -z "${NB_HS}"          ]] && NB_HS=0
}

# Le code HTTP distingue un service injoignable d'une clé refusée : sans cette
# distinction, une mauvaise clé ferait chercher une panne réseau inexistante.
CODE_HTTP=$(curl -sS -m "${TIMEOUT}" -o /dev/null --config <(option_curl header "X-Api-Key: ${API_KEY}") \
    -w '%{http_code}' "${BASE_URL}/health" 2>/dev/null)

case "${CODE_HTTP}" in
    200)      : ;;
    401|403)  echo "UNKNOWN - Clé API refusée par ${APPLICATION} (HTTP ${CODE_HTTP})"; exit $UNKNOWN ;;
    000|"")   echo "CRITICAL - ${APPLICATION} injoignable sur ${HOST}:${PORT}"; exit $CRITICAL ;;
    *)        echo "CRITICAL - ${APPLICATION} répond HTTP ${CODE_HTTP} sur ${HOST}:${PORT}"; exit $CRITICAL ;;
esac

collecter

if ! echo "${SANTE}" | jq -e . &>/dev/null; then
    echo "UNKNOWN - Réponse illisible de ${APPLICATION}"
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

FILE=$(interroger "queue?pageSize=200")
RACINES=$(interroger "rootfolder")

MESSAGES=$(echo "${SANTE}" | jq -r '[.[] | .message] | join(" / ")' 2>/dev/null)
# Un téléchargement en warning/error reste en file indéfiniment sans intervention
NB_BLOQUES=$(echo "${FILE}" | jq '[.records[]? | select(.trackedDownloadStatus=="warning" or .trackedDownloadStatus=="error" or .status=="failed")] | length' 2>/dev/null)
NB_FILE=$(echo "${FILE}" | jq '.totalRecords // 0' 2>/dev/null)
DISQUE_GO=$(echo "${RACINES}" | jq '[.[].freeSpace | numbers] | min | values / 1073741824 | floor' 2>/dev/null)

[[ -z "${NB_BLOQUES}" ]] && NB_BLOQUES=0
[[ -z "${NB_FILE}"    ]] && NB_FILE=0

PERFDATA="'alertes_sante'=${NB_ALERTES};${WARN};${CRIT};0 'alertes_erreur'=${NB_ERREURS} 'indexeurs_hs'=${NB_HS} 'indexeurs_traces_echec'=${NB_TRACES} 'telechargements_bloques'=${NB_BLOQUES} 'file_attente'=${NB_FILE}${DISQUE_GO:+ 'espace_libre'=${DISQUE_GO}GB;${DISQUE_MINI};;0}"

if [[ "${NB_ERREURS}" -gt 0 ]] || [[ "${NB_ALERTES}" -ge "${CRIT}" ]]; then
    SORTIE="CRITICAL - ${APPLICATION} : ${NB_ALERTES} alerte(s) dont ${NB_ERREURS} en erreur${RELANCE_FAITE} : ${MESSAGES}"
    echo "$(echo "${SORTIE}" | cut -c1-300) | ${PERFDATA}"
    exit $CRITICAL
elif [[ "${NB_ALERTES}" -ge "${WARN}" ]]; then
    SORTIE="WARNING - ${APPLICATION} : ${NB_ALERTES} alerte(s) de santé${RELANCE_FAITE} : ${MESSAGES}"
    echo "$(echo "${SORTIE}" | cut -c1-300) | ${PERFDATA}"
    exit $WARNING
elif [[ -n "${DISQUE_GO}" && "${DISQUE_GO}" -lt "${DISQUE_MINI}" ]]; then
    echo "WARNING - ${APPLICATION} : plus que ${DISQUE_GO} Go libres sur le dossier racine le plus rempli | ${PERFDATA}"
    exit $WARNING
elif [[ -z "${DISQUE_GO}" ]] || ! echo "${FILE}" | jq -e '.records' &>/dev/null; then
    echo "UNKNOWN - ${APPLICATION} : aucune alerte de santé, mais file d'attente ou dossiers racine illisibles | ${PERFDATA}"
    exit $UNKNOWN
elif [[ "${NB_BLOQUES}" -gt 0 ]]; then
    echo "WARNING - ${APPLICATION} : ${NB_BLOQUES} téléchargement(s) bloqué(s) sur ${NB_FILE} en file | ${PERFDATA}"
    exit $WARNING
else
    echo "OK - ${APPLICATION} : aucune alerte, ${NB_FILE} en file, ${DISQUE_GO:-?} Go libres${RELANCE_FAITE} | ${PERFDATA}"
    exit $OK
fi
