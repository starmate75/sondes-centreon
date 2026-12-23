#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_configuration.sh
# Description : Vérifie la configuration de service d'un cluster Scale
#               Computing, celle dont l'absence rend le cluster muet ou
#               insupportable sans rien casser :
#                 alertes  : au moins une destination d'alerte (e-mail ou
#                            syslog), dernier envoi/test non en erreur
#                 smtp     : serveur SMTP renseigné si des destinataires
#                            e-mail existent, dernière tâche non en erreur
#                 ntp      : au moins une source de temps
#                 dns      : au moins un serveur DNS, dernière tâche DNS
#                            non en erreur (vu en prod : création échouée au
#                            déploiement, « File writer failed », jamais
#                            réappliquée — corrigé en réenregistrant la
#                            configuration DNS)
#                 enregistrement : cluster enregistré auprès de Scale et
#                            dernières données transmises acceptées
#                            (clusterDataHash = clusterDataHashAccepted)
#                 spec     : pas de changement de configuration en attente
#                            (clusterSpecDesired renseigné et différent de
#                            clusterSpecCurrent). En régime normal, Desired
#                            est vide et Current contient le réseau des
#                            nœuds (constaté le 2026-10-07 sur 3 clusters)
#               Chaque contrôle peut être désactivé avec -i ; un contrôle
#               désactivé n'interroge pas son endpoint.
# Date        : 2026-12-23
# Version     : 1.5
# Usage       : ./check_scale_configuration.sh -H <ip_cluster> [-i <contrôle1,contrôle2>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tous les contrôles :
#   ./check_scale_configuration.sh -H 10.172.120.69
#
#   Sans l'enregistrement Scale ni le syslog/e-mail :
#   ./check_scale_configuration.sh -H 10.172.120.69 -i enregistrement,alertes,smtp
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_configuration.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_configuration]=/usr/lib/nagios/plugins/check_scale_configuration.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_configuration -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_configuration : /usr/lib/nagios/plugins/check_scale_configuration.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_configuration!$HOSTADDRESS$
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
    echo "Usage : $(basename "$0") -H <ip_cluster> [-i <contrôle1,contrôle2>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du cluster Scale Computing (obligatoire)"
    echo "  -i  Contrôles ignorés, séparés par des virgules, parmi :"
    echo "      alertes, smtp, ntp, dns, enregistrement, spec (défaut: aucun)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -i enregistrement,alertes,smtp"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Configuration complète"
    echo "  1 = WARNING  Envoi d'alerte en erreur, NTP/DNS absent, enregistrement ou spec non à jour"
    echo "  2 = CRITICAL Aucune destination d'alerte, ou destinataires e-mail sans serveur SMTP"
    echo "  3 = UNKNOWN  API injoignable, credentials manquants, ou erreur inattendue"
    exit 0
}

# Indique si le contrôle passé en argument est actif (absent de -i)
controle_actif() {
    [[ ",${controles_ignores// /}," != *",$1,"* ]]
}

# Retient un défaut : niveau (1/2) et message
signaler() {
    (( $1 > etat_final )) && etat_final=$1
    details+="$2 / "
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_cluster=""
timeout_api=10
controles_ignores=""

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:i:t:h" opt; do
    case $opt in
        H) ip_cluster="$OPTARG" ;;
        i) controles_ignores="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_cluster:-}" ]] && { echo "UNKNOWN - Adresse IP du cluster manquante (-H)"; exit $STATE_UNKNOWN; }
for controle in ${controles_ignores//,/ }; do
    [[ "$controle" =~ ^(alertes|smtp|ntp|dns|enregistrement|spec)$ ]] || { echo "UNKNOWN - Contrôle inconnu dans -i : ${controle}"; exit $STATE_UNKNOWN; }
done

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

# ── Contrôles ──────────────────────────────────────────────────────────────
etat_final=$STATE_OK
details=""
verifies=""

# Destinations d'alerte (e-mail + syslog) et SMTP partagent les destinataires
if controle_actif alertes || controle_actif smtp; then
    appeler_api "$ip_cluster" "AlertEmailTarget" json_email
    nb_email=$(jq 'length' <<< "$json_email")
fi

if controle_actif alertes; then
    appeler_api "$ip_cluster" "AlertSyslogTarget" json_syslog
    nb_syslog=$(jq 'length' <<< "$json_syslog")
    if (( nb_email + nb_syslog == 0 )); then
        signaler 2 "aucune destination d'alerte (ni e-mail ni syslog) : les alertes du cluster ne partent nulle part"
    fi
    en_erreur=$(jq -rn --slurpfile e <(echo "$json_email") --slurpfile s <(echo "$json_syslog") '
        [ ($e[0][] | select(.latestTaskTag.state == "ERROR") | .emailAddress),
          ($s[0][] | select(.latestTaskTag.state == "ERROR") | "syslog \(.host)") ] | join(", ")')
    [[ -n "$en_erreur" ]] && signaler 1 "dernier envoi d'alerte en erreur vers ${en_erreur}"
    verifies+="alertes (${nb_email} e-mail, ${nb_syslog} syslog), "
fi

if controle_actif smtp; then
    appeler_api "$ip_cluster" "AlertSMTPConfig" json_smtp
    serveur_smtp=$(jq -r '[ .[].smtpServer // empty | select(length > 0) ] | first // empty' <<< "$json_smtp")
    if (( nb_email > 0 )) && [[ -z "$serveur_smtp" ]]; then
        signaler 2 "${nb_email} destinataire(s) e-mail mais aucun serveur SMTP"
    fi
    [[ "$(jq -r '[ .[] | select(.latestTaskTag.state == "ERROR") ] | length' <<< "$json_smtp")" != "0" ]] \
        && signaler 1 "dernière tâche SMTP (${serveur_smtp:-?}) en erreur"
    verifies+="smtp${serveur_smtp:+ (${serveur_smtp})}, "
fi

if controle_actif ntp; then
    appeler_api "$ip_cluster" "TimeSource" json_ntp
    sources=$(jq -r '[ .[].host // empty | select(length > 0) ] | join(" ")' <<< "$json_ntp")
    [[ -z "$sources" ]] && signaler 1 "aucune source de temps (NTP) configurée"
    [[ "$(jq -r '[ .[] | select(.latestTaskTag.state == "ERROR") ] | length' <<< "$json_ntp")" != "0" ]] \
        && signaler 1 "dernière tâche NTP en erreur"
    verifies+="ntp${sources:+ (${sources})}, "
fi

if controle_actif dns; then
    appeler_api "$ip_cluster" "DNSConfig" json_dns
    serveurs=$(jq -r '[ .[].serverIPs[]? | select(length > 0) ] | join(" ")' <<< "$json_dns")
    [[ -z "$serveurs" ]] && signaler 1 "aucun serveur DNS configuré"
    erreur_dns=$(jq -r '[ .[] | .latestTaskTag | select(.state == "ERROR") | "\(.formattedDescription // "tâche DNS") du \(.modified // 0 | strftime("%d/%m/%Y")) : \((.formattedMessage // "") | split(":")[0])" ] | first // empty' <<< "$json_dns")
    [[ -n "$erreur_dns" ]] && signaler 1 "dernière tâche DNS en erreur (${erreur_dns})"
    verifies+="dns${serveurs:+ (${serveurs})}, "
fi

if controle_actif enregistrement; then
    appeler_api "$ip_cluster" "Registration" json_enreg
    if [[ "$(jq 'length' <<< "$json_enreg")" == "0" ]]; then
        signaler 1 "cluster non enregistré auprès de Scale Computing (support)"
    elif [[ "$(jq -r '.[0] | ((.clusterDataHash // "") == (.clusterDataHashAccepted // "")) | tostring' <<< "$json_enreg")" != "true" ]]; then
        signaler 1 "dernières données d'enregistrement non acceptées par Scale (clusterDataHash ≠ clusterDataHashAccepted)"
    fi
    verifies+="enregistrement, "
fi

if controle_actif spec; then
    appeler_api "$ip_cluster" "ClusterSpec" json_spec
    [[ "$(jq -r '[ .[] | select((.clusterSpecDesired // "") != "" and .clusterSpecDesired != (.clusterSpecCurrent // "")) ] | length' <<< "$json_spec")" != "0" ]] \
        && signaler 1 "changement de configuration en attente d'application (clusterSpecDesired ≠ clusterSpecCurrent)"
    verifies+="spec, "
fi

if [[ -z "$verifies" ]]; then
    echo "UNKNOWN - Tous les contrôles sont désactivés (-i)"
    exit $STATE_UNKNOWN
fi

case $etat_final in
    2) echo "CRITICAL - ${details% / }" ;;
    1) echo "WARNING - ${details% / }" ;;
    *) echo "OK - Configuration complète : ${verifies%, }" ;;
esac
exit $etat_final
