#!/usr/bin/env bash
# =============================================================================
# NOM         : check_authentik_securite.sh
# DESCRIPTION : Surveillance sécurité d'Authentik : tentatives d'intrusion
#               (échecs de connexion répétés, requêtes suspectes), actions
#               sensibles (usurpation d'identité, accès aux secrets, création
#               de comptes) et disponibilité du portier d'authentification
# USAGE       : check_authentik_securite.sh -H <host> [-p <port>] [-T <token>]
#               [-m <minutes>] [-w <warn_echecs>] [-c <crit_echecs>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.4
# MODIF       : 1.4 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Authentik est le portier de tous les services exposés sur Internet. Deux
#   risques distincts, tous deux couverts ici :
#
#   1. DISPONIBILITÉ — s'il tombe, tout l'accès externe tombe avec lui, sans
#      qu'aucune sonde applicative ne le signale (les services restent sains
#      derrière, simplement plus personne ne les atteint).
#
#   2. INTRUSION — les échecs de connexion répétés depuis une ou plusieurs IP
#      signent une attaque par force brute ou par bourrage d'identifiants.
#      Certaines actions sont anormales par nature et remontent en CRITICAL
#      sans seuil : usurpation d'identité et requête suspecte détectée par
#      Authentik lui-même.
#
#   Les IP sont celles vues par Authentik. Un accès au nom externe depuis le
#   LAN traverse le NAT de la box et apparaît sous son adresse (192.0.2.1) :
#   ce n'est pas une anomalie.
# =============================================================================
# CONFIGURATION : jeton API via fichier (recommandé) ou option -T
#
#   sudo bash -c 'cat > /etc/centreon/supervision_arr.conf << EOF
#   # Jeton API Authentik — porté par un compte dédié à la supervision
#   AK_TOKEN="xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
#   EOF'
#   sudo chmod 640 /etc/centreon/supervision_arr.conf
#   sudo chown root:centreon-engine /etc/centreon/supervision_arr.conf
#
#   Création du jeton : Directory > Tokens > Create, intent "API Token".
#   Un compte en lecture seule suffit : la sonde ne fait que des GET.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Surveillance standard, fenêtre de 15 min :
#   ./check_authentik_securite.sh -H 192.0.2.198 -w 5 -c 15
#
#   Fenêtre élargie à 1 heure, seuils plus tolérants :
#   ./check_authentik_securite.sh -H 192.0.2.198 -m 60 -w 10 -c 30
#
#   IMPORTANT : la fenêtre (-m) doit couvrir l'intervalle de contrôle du
#   service dans Centreon, sinon des évènements passent entre deux exécutions.
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_authentik_securite.sh -H $HOSTADDRESS$ -p $_SERVICEPORT$ -m $_SERVICEFENETRE$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_authentik]=/usr/lib/nagios/plugins/check_authentik_securite.sh -H 127.0.0.1 -m $ARG1$ -w $ARG2$ -c $ARG3$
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

# Valeurs par défaut
HOST=""
PORT=9000
TOKEN=""
# Fenêtre longue : signaux d'attaque. Une tentative d'intrusion doit rester
# visible plusieurs jours, sinon l'alerte passe entre deux consultations.
FENETRE=10080
# Fenêtre courte : actions d'administration. Légitimes quand c'est l'admin qui
# les fait ; sur 7 jours elles maintiendraient une alerte permanente.
FENETRE_ADMIN=1440
WARN=5
CRIT=15
TIMEOUT=20

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

usage() {
    echo "Usage: ${PROGNAME} -H <host> [-p <port>] [-T <token>]"
    echo "       [-m <minutes>] [-M <minutes>] [-w <warn_echecs>] [-c <crit_echecs>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -H  Hôte Authentik (obligatoire)"
    echo "  -p  Port de l'API (défaut: ${PORT})"
    echo "  -T  Jeton API (défaut: AK_TOKEN dans ${CREDENTIALS_FILE})"
    echo "  -m  Fenêtre des signaux d'attaque, en minutes (défaut: ${FENETRE} = 7 jours)"
    echo "      échecs de connexion, requêtes suspectes, usurpations d'identité"
    echo "  -M  Fenêtre des actions d'administration, en minutes (défaut: ${FENETRE_ADMIN} = 24 h)"
    echo "      créations de comptes, changements de mot de passe, accès aux secrets"
    echo "  -w  Seuil WARNING échecs de connexion sur la fenêtre longue (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL échecs de connexion sur la fenêtre longue (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "H:p:T:m:M:w:c:t:h" opt; do
    case "${opt}" in
        H) HOST="${OPTARG}" ;;
        p) PORT="${OPTARG}" ;;
        T) TOKEN="${OPTARG}" ;;
        m) FENETRE="${OPTARG}" ;;
        M) FENETRE_ADMIN="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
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

if [[ -z "${TOKEN}" ]] && [[ -r "${CREDENTIALS_FILE}" ]]; then
    # shellcheck source=/dev/null
    source "${CREDENTIALS_FILE}"
    TOKEN="${AK_TOKEN:-}"
fi
[[ -z "${TOKEN}" ]] && { echo "UNKNOWN - Jeton absent (option -T ou AK_TOKEN dans ${CREDENTIALS_FILE})"; exit $UNKNOWN; }

readonly BASE_URL="http://${HOST}:${PORT}"

# --- 1. Disponibilité du portier ---------------------------------------------
# "ready" vérifie aussi la base de données et le cache, contrairement à "live".
CODE_SANTE=$(curl -sS -m "${TIMEOUT}" -o /dev/null -w "%{http_code}" "${BASE_URL}/-/health/ready/" 2>/dev/null)
if [[ "${CODE_SANTE}" != "200" ]]; then
    echo "CRITICAL - Authentik ne répond plus (/-/health/ready = ${CODE_SANTE:-aucune réponse}) : tous les services exposés sont inaccessibles | 'echecs_connexion'=0 'ip_distinctes'=0 'evenements_sensibles'=0 'sante'=0"
    exit $CRITICAL
fi

# --- 2. Analyse des évènements sur la fenêtre glissante -----------------------
# L'API plafonne à 100 évènements par page quel que soit page_size, et ne sait
# pas filtrer sur la date (created__gte est ignoré). Une requête générique
# noierait donc les échecs de connexion dans le trafic courant. On interroge
# chaque action séparément : le filtre "action" est, lui, bien pris en compte.
recuperer_action() {
    curl -sS -m "${TIMEOUT}" --config <(option_curl header "Authorization: Bearer ${TOKEN}") \
        "${BASE_URL}/api/v3/events/events/?action=$1&page_size=100" 2>/dev/null
}

# Ne garde que les évènements de la fenêtre demandée et renvoie leur nombre
# $1 = charge JSON, $2 = fenêtre en minutes
compter_recents() {
    # TZ=UTC : jq 1.6 (Debian 12) décale fromdateiso8601 d'une heure en heure d'été
    echo "$1" | TZ=UTC jq --argjson f "${2}" '
        (now - ($f * 60)) as $limite
        | [ .results[]? | select((.created | sub("\\.[0-9]+"; "") | fromdateiso8601) > $limite) ]
        | length' 2>/dev/null
}

ECHECS_BRUT=$(recuperer_action "login_failed")
[[ -z "${ECHECS_BRUT}" ]] && { echo "UNKNOWN - API des évènements injoignable"; exit $UNKNOWN; }
if ! echo "${ECHECS_BRUT}" | jq -e '.results' &>/dev/null; then
    echo "UNKNOWN - Réponse illisible (jeton refusé ?)"
    exit $UNKNOWN
fi

# Échecs de connexion : compte, IP distinctes et comptes visés
DETAIL_ECHECS=$(echo "${ECHECS_BRUT}" | TZ=UTC jq -r --argjson f "${FENETRE}" '
  (now - ($f * 60)) as $limite
  | [ .results[]? | select((.created | sub("\\.[0-9]+"; "") | fromdateiso8601) > $limite) ] as $e
  | "\($e | length)|\([ $e[] | .client_ip ] | unique | length)|\([ $e[] | .client_ip ] | unique | join(", "))|\([ $e[] | .context.username // "?" ] | unique | join(", "))"
' 2>/dev/null)
[[ -z "${DETAIL_ECHECS}" ]] && { echo "UNKNOWN - Analyse des échecs de connexion impossible"; exit $UNKNOWN; }
IFS='|' read -r NB_ECHECS NB_IPS LISTE_IPS COMPTES <<< "${DETAIL_ECHECS}"

# Signaux d'attaque : fenêtre longue
SUSPECTS=$(compter_recents "$(recuperer_action "suspicious_request")" "${FENETRE}")
USURPATION=$(compter_recents "$(recuperer_action "impersonation_started")" "${FENETRE}")

# Actions d'administration : fenêtre courte, sinon les opérations légitimes de
# l'admin maintiendraient une alerte permanente sur toute la fenêtre longue.
SECRETS=$(compter_recents "$(recuperer_action "secret_view")" "${FENETRE_ADMIN}")
MOTDEPASSE=$(compter_recents "$(recuperer_action "password_set")" "${FENETRE_ADMIN}")
CONNEXIONS=$(compter_recents "$(recuperer_action "login")" "${FENETRE_ADMIN}")

# Exceptions : trois actions distinctes, cumulées, sur la fenêtre courte
EXCEPTIONS=0
for action in policy_exception system_exception configuration_error; do
    n=$(compter_recents "$(recuperer_action "${action}")" "${FENETRE_ADMIN}")
    EXCEPTIONS=$(( EXCEPTIONS + ${n:-0} ))
done

# Création de comptes ou de groupes : filtrer les objets métier parmi model_created
COMPTES_CREES=$(recuperer_action "model_created" | TZ=UTC jq --argjson f "${FENETRE_ADMIN}" '
    (now - ($f * 60)) as $limite
    | [ .results[]?
        | select((.created | sub("\\.[0-9]+"; "") | fromdateiso8601) > $limite)
        | select((.context.model.app // "") == "authentik_core")
        | select((.context.model.model_name // "") == "user" or (.context.model.model_name // "") == "group") ]
    | length' 2>/dev/null)

# Un compteur vide signifie « rien à signaler », pas une erreur d'exécution
for var in NB_ECHECS NB_IPS SUSPECTS USURPATION SECRETS MOTDEPASSE EXCEPTIONS COMPTES_CREES CONNEXIONS; do
    [[ -z "${!var}" ]] && printf -v "${var}" '%s' 0
done

SENSIBLES=$(( SUSPECTS + USURPATION + SECRETS + MOTDEPASSE + COMPTES_CREES ))

PERFDATA="'echecs_connexion'=${NB_ECHECS};${WARN};${CRIT};0 'ip_distinctes'=${NB_IPS} 'evenements_sensibles'=${SENSIBLES} 'requetes_suspectes'=${SUSPECTS} 'usurpations'=${USURPATION} 'exceptions'=${EXCEPTIONS} 'connexions_reussies'=${CONNEXIONS} 'sante'=1"

ALERTES=""
[[ "${USURPATION}"    -gt 0 ]] && ALERTES="${ALERTES}${USURPATION} usurpation(s) d'identité / "
[[ "${SUSPECTS}"      -gt 0 ]] && ALERTES="${ALERTES}${SUSPECTS} requête(s) suspecte(s) / "
[[ "${SECRETS}"       -gt 0 ]] && ALERTES="${ALERTES}${SECRETS} accès à des secrets / "
[[ "${COMPTES_CREES}" -gt 0 ]] && ALERTES="${ALERTES}${COMPTES_CREES} compte(s)/groupe(s) créé(s) / "
[[ "${MOTDEPASSE}"    -gt 0 ]] && ALERTES="${ALERTES}${MOTDEPASSE} mot(s) de passe modifié(s) / "

# Exprime les fenêtres en jours ou en heures selon leur durée, plus lisible
lisible() {
    if   [[ "$1" -ge 1440 ]]; then echo "$(( $1 / 1440 )) j"
    elif [[ "$1" -ge 60   ]]; then echo "$(( $1 / 60 )) h"
    else echo "$1 min"; fi
}
F_LONGUE=$(lisible "${FENETRE}")
F_COURTE=$(lisible "${FENETRE_ADMIN}")

# Usurpation et requête suspecte sont anormales par nature : pas de seuil.
if [[ "${USURPATION}" -gt 0 ]] || [[ "${SUSPECTS}" -gt 0 ]]; then
    echo "$(echo "CRITICAL - Intrusion possible sur ${F_LONGUE} : ${ALERTES% / }" | cut -c1-300) | ${PERFDATA}"
    exit $CRITICAL
fi

if [[ "${NB_ECHECS}" -ge "${CRIT}" ]]; then
    echo "$(echo "CRITICAL - ${NB_ECHECS} échec(s) de connexion sur ${F_LONGUE} depuis ${NB_IPS} IP (${LISTE_IPS}) sur : ${COMPTES} - tentative d'intrusion probable" | cut -c1-300) | ${PERFDATA}"
    exit $CRITICAL
elif [[ "${NB_ECHECS}" -ge "${WARN}" ]]; then
    echo "$(echo "WARNING - ${NB_ECHECS} échec(s) de connexion sur ${F_LONGUE} depuis ${NB_IPS} IP (${LISTE_IPS}) sur : ${COMPTES}" | cut -c1-300) | ${PERFDATA}"
    exit $WARNING
elif [[ -n "${ALERTES}" ]]; then
    echo "$(echo "WARNING - Action d'administration sur ${F_COURTE} : ${ALERTES% / } - à confirmer si ce n'est pas vous" | cut -c1-300) | ${PERFDATA}"
    exit $WARNING
elif [[ "${EXCEPTIONS}" -gt 0 ]]; then
    echo "WARNING - ${EXCEPTIONS} exception(s) de politique ou de configuration sur ${F_COURTE} | ${PERFDATA}"
    exit $WARNING
else
    # Annoncer « aucun échec » alors que le compteur en montre serait trompeur :
    # sous le seuil ne veut pas dire absent.
    if [[ "${NB_ECHECS}" -gt 0 ]]; then
        DETAIL_OK="${NB_ECHECS} échec(s) de connexion sur ${F_LONGUE} (sous le seuil de ${WARN}) depuis ${LISTE_IPS}"
    else
        DETAIL_OK="aucun échec de connexion sur ${F_LONGUE}"
    fi
    echo "OK - Authentik opérationnel, ${DETAIL_OK}, aucune intrusion ni action sensible (${CONNEXIONS} connexion(s) réussie(s)) | ${PERFDATA}"
    exit $OK
fi
