#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_maj_disponible.sh
# Description : Signale les mises à jour HyperCore disponibles et non
#               appliquées sur un cluster Scale Computing (endpoint
#               /rest/v1/Update, comparé à Cluster.icosVersion). L'alerte
#               porte sur l'ancienneté de la plus ancienne mise à jour en
#               attente, pas sur sa simple présence : une version sortie la
#               veille n'est pas un retard.
#               Update.timestamp n'est PAS la date de publication (constaté
#               le 2026-10-07 : deux versions différentes portant le même
#               horodatage, celui de la dernière recherche de mises à jour).
#               L'ancienneté est donc mesurée depuis la première fois où la
#               sonde a vu chaque version, mémorisée dans un fichier d'état
#               par cluster (-d) ; les versions appliquées en sont purgées.
#               À ne pas confondre avec check_scale_update_firmware.sh, qui
#               surveille une mise à jour bloquée en cours d'application.
# Date        : 2026-12-23
# Version     : 1.3
# Usage       : ./check_scale_maj_disponible.sh -H <ip_cluster> [-w <jours>] [-c <jours>] [-d <répertoire>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (30 j / 90 j) :
#   ./check_scale_maj_disponible.sh -H 10.172.120.69
#
#   WARNING seul, sans CRITICAL :
#   ./check_scale_maj_disponible.sh -H 10.172.120.69 -w 60 -c 0
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_maj_disponible.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_maj_disponible]=/usr/lib/nagios/plugins/check_scale_maj_disponible.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_maj_disponible -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_maj_disponible : /usr/lib/nagios/plugins/check_scale_maj_disponible.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_maj_disponible!$HOSTADDRESS$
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
    echo "Usage : $(basename "$0") -H <ip_cluster> [-w <jours>] [-c <jours>] [-d <répertoire>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du cluster Scale Computing (obligatoire)"
    echo "  -w  Ancienneté de la plus ancienne mise à jour en attente déclenchant le WARNING, en jours (défaut: 30)"
    echo "  -c  Idem pour le CRITICAL, en jours (défaut: 90 ; 0 = jamais CRITICAL)"
    echo "  -d  Répertoire du fichier d'état (première détection de chaque version) (défaut: /var/tmp)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -w 60 -c 0"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       HyperCore à jour, ou mise à jour détectée depuis moins de -w jours"
    echo "  1 = WARNING  Mise à jour disponible depuis plus de -w jours"
    echo "  2 = CRITICAL Mise à jour disponible depuis plus de -c jours"
    echo "  3 = UNKNOWN  API injoignable, credentials manquants, fichier d'état non accessible, ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_cluster=""
timeout_api=10
seuil_warning=30
seuil_critique=90
repertoire_etat="/var/tmp"

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:w:c:d:t:h" opt; do
    case $opt in
        H) ip_cluster="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
        d) repertoire_etat="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_cluster:-}" ]] && { echo "UNKNOWN - Adresse IP du cluster manquante (-H)"; exit $STATE_UNKNOWN; }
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

# Seuil CRITICAL désactivé (-c 0) : laissé vide dans la perfdata.
seuil_critique_perf=$seuil_critique
(( seuil_critique == 0 )) && seuil_critique_perf=""

# ── Appels API REST Scale ──────────────────────────────────────────────────
appeler_api "$ip_cluster" "Cluster" json_cluster
appeler_api "$ip_cluster" "Update" json_maj

version_actuelle=$(echo "$json_cluster" | jq -r '.[0].icosVersion // empty' 2>/dev/null)
if [[ -z "$version_actuelle" ]]; then
    echo "UNKNOWN - Version HyperCore (Cluster.icosVersion) introuvable sur ${ip_cluster}"
    exit $STATE_UNKNOWN
fi

# ── Mises à jour plus récentes que la version installée ────────────────────
# Versions comparées en tableaux d'entiers [majeure, mineure, révision, build]
# (jq compare les tableaux élément par élément) ; une version illisible est
# conservée par prudence. Une ligne par mise à jour : version<US>description,
# de la plus ancienne à la plus récente.
resultat=$(echo "$json_maj" | jq -r --arg actuelle "$version_actuelle" '
    def numeros: [ splits("\\.") | tonumber? ];
    ($actuelle | numeros) as $v_actuelle |
    [ .[]
      | ([ .majorVersion, .minorVersion, .revision, .buildID ] | map(select(. != null))) as $v
      | select(($v | length) < 4 or ($v_actuelle | length) < 4 or $v > $v_actuelle)
      | { version: ((.uuid // ($v | map(tostring) | join("."))) | tostring), cle: $v, description: (.description // "") } ]
    | sort_by(.cle)[]
    | [ .version, .description ] | join("\u001f")
' 2>/dev/null)

if [[ $? -ne 0 ]]; then
    echo "UNKNOWN - Réponse API illisible sur ${ip_cluster}"
    exit $STATE_UNKNOWN
fi

# ── Première détection de chaque version (fichier d'état) ─────────────────
# Format : version<TAB>timestamp de première détection. Réécrit à chaque
# passage avec les seules versions encore en attente.
# Un fichier par utilisateur : un lancement manuel (root, compte d'admin)
# ne crée pas un fichier que centreon-engine ne pourrait plus remplacer
# dans /var/tmp (répertoire sticky).
fichier_etat="${repertoire_etat}/check_scale_maj_disponible_${ip_cluster}_$(id -un).etat"
declare -A premiere_detection=()
if [[ -f "$fichier_etat" ]]; then
    while IFS=$'\t' read -r version horodatage; do
        [[ -n "$version" && "$horodatage" =~ ^[0-9]+$ ]] && premiere_detection[$version]=$horodatage
    done < "$fichier_etat"
fi

maintenant=$(date +%s)
plus_ancienne=$maintenant
contenu_etat=""
while IFS=$'\x1f' read -r version description; do
    [[ -z "$version" ]] && continue
    detection=${premiere_detection[$version]:-$maintenant}
    (( detection < plus_ancienne )) && plus_ancienne=$detection
    contenu_etat+="${version}"$'\t'"${detection}"$'\n'
done <<< "$resultat"

if ! { printf '%s' "$contenu_etat" > "${fichier_etat}.tmp"; } 2>/dev/null || ! mv -f "${fichier_etat}.tmp" "$fichier_etat" 2>/dev/null; then
    echo "UNKNOWN - Fichier d'état non inscriptible : ${fichier_etat} (option -d)"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" ]]; then
    echo "OK - HyperCore à jour (version ${version_actuelle}) | 'maj_en_attente'=0;;;0 'anciennete_j'=0;${seuil_warning};${seuil_critique_perf};0"
    exit $STATE_OK
fi

nb_maj=$(wc -l <<< "$resultat")
IFS=$'\x1f' read -r version_recente description_recente <<< "$(tail -n1 <<< "$resultat")"
anciennete=$(( (maintenant - plus_ancienne) / 86400 ))

message="${nb_maj} mise(s) à jour HyperCore disponible(s), détectée(s) depuis ${anciennete} j : la plus récente ${version_recente}${description_recente:+ (${description_recente})}, version actuelle ${version_actuelle}"
perfdata="'maj_en_attente'=${nb_maj};;;0 'anciennete_j'=${anciennete};${seuil_warning};${seuil_critique_perf};0"

if (( seuil_critique > 0 && anciennete >= seuil_critique )); then
    echo "CRITICAL - ${message} | ${perfdata}"; exit $STATE_CRITICAL
elif (( anciennete >= seuil_warning )); then
    echo "WARNING - ${message} | ${perfdata}"; exit $STATE_WARNING
fi
echo "OK - ${message} (seuil ${seuil_warning} j) | ${perfdata}"
exit $STATE_OK
