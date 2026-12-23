#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_taches_echec.sh
# Description : Remonte les tâches Scale Computing terminées en erreur
#               (TaskTag.state = ERROR) sur une période glissante (snapshot,
#               réplication, migration, mise à jour…). Complète
#               check_scale_cluster.sh, qui ne voit que la dernière tâche :
#               une tâche en échec suivie d'une tâche réussie y est invisible.
#               Date retenue pour la période : la plus récente de completed,
#               modified et created.
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_scale_taches_echec.sh -H <ip_cluster> [-p <heures>] [-w <nb>] [-c <nb>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Échecs des dernières 24 h (WARNING dès 1, CRITICAL dès 3) :
#   ./check_scale_taches_echec.sh -H 10.172.120.69
#
#   Fenêtre d'une heure, CRITICAL dès le premier échec :
#   ./check_scale_taches_echec.sh -H 10.172.120.69 -p 1 -w 1 -c 1
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_taches_echec.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_taches_echec]=/usr/lib/nagios/plugins/check_scale_taches_echec.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_taches_echec -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_taches_echec : /usr/lib/nagios/plugins/check_scale_taches_echec.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_taches_echec!$HOSTADDRESS$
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
    echo "Usage : $(basename "$0") -H <ip_cluster> [-p <heures>] [-w <nb>] [-c <nb>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du cluster Scale Computing (obligatoire)"
    echo "  -p  Période glissante examinée, en heures (défaut: 24)"
    echo "  -w  Nombre de tâches en erreur déclenchant le WARNING (défaut: 1)"
    echo "  -c  Nombre de tâches en erreur déclenchant le CRITICAL (défaut: 3)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -p 1 -w 1 -c 1"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Aucune tâche en erreur sur la période"
    echo "  1 = WARNING  Au moins -w tâche(s) en erreur"
    echo "  2 = CRITICAL Au moins -c tâche(s) en erreur"
    echo "  3 = UNKNOWN  API injoignable, credentials manquants, ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_cluster=""
timeout_api=10
periode=24
seuil_warning=1
seuil_critique=3

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:p:w:c:t:h" opt; do
    case $opt in
        H) ip_cluster="$OPTARG" ;;
        p) periode="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_cluster:-}" ]] && { echo "UNKNOWN - Adresse IP du cluster manquante (-H)"; exit $STATE_UNKNOWN; }
for valeur in "$periode" "$seuil_warning" "$seuil_critique"; do
    [[ "$valeur" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Valeur non entière : ${valeur}"; exit $STATE_UNKNOWN; }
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

# ── Appel API REST Scale ───────────────────────────────────────────────────
appeler_api "$ip_cluster" "TaskTag" json

# ── Tâches en erreur sur la période ────────────────────────────────────────
# Une ligne par tâche, de la plus récente à la plus ancienne :
# timestamp<US>description<US>message.
depuis=$(( $(date +%s) - periode * 3600 ))
resultat=$(echo "$json" | jq -r --argjson depuis "$depuis" '
    def secondes: if . == null then 0 elif . > 100000000000 then (. / 1000 | floor) else . end;
    def avec_parametres($texte; $params): [ $texte, (($params // []) | map(tostring) | join(", ")) ] | map(select(length > 0)) | join(" : ");
    [ .[] | select(.state == "ERROR")
      | . + { ts: ([ (.completed | secondes), (.modified | secondes), (.created | secondes) ] | max) }
      | select(.ts >= $depuis) ]
    | sort_by(-.ts)[]
    | [ (.ts | tostring),
        avec_parametres(.formattedDescription // ""; .descriptionParameters),
        avec_parametres(.formattedMessage // ""; .messageParameters) ]
    | join("\u001f")
' 2>/dev/null)

if [[ $? -ne 0 ]]; then
    echo "UNKNOWN - Réponse API illisible sur ${ip_cluster}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" ]]; then
    echo "OK - Aucune tâche en erreur sur les ${periode} dernières heures | 'taches_echec'=0;${seuil_warning};${seuil_critique};0"
    exit $STATE_OK
fi

nb_echecs=0
details=""
while IFS=$'\x1f' read -r horodatage description message; do
    (( nb_echecs++ ))
    details+="$(date -d "@${horodatage}" '+%d/%m %H:%M') ${description:-tâche sans description}${message:+ — ${message}} / "
done <<< "$resultat"

perfdata="'taches_echec'=${nb_echecs};${seuil_warning};${seuil_critique};0"
message="${nb_echecs} tâche(s) en erreur sur les ${periode} dernières heures : ${details% / }"

if (( nb_echecs >= seuil_critique )); then
    echo "CRITICAL - ${message} | ${perfdata}"; exit $STATE_CRITICAL
elif (( nb_echecs >= seuil_warning )); then
    echo "WARNING - ${message} | ${perfdata}"; exit $STATE_WARNING
fi
echo "OK - ${message} (sous le seuil ${seuil_warning}) | ${perfdata}"
exit $STATE_OK
