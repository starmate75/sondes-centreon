#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_capacity.sh
# Description : Supervise la capacité de stockage (scribe/scribeTier1), la
#               partition OS (root) et la restriction globale de capacité des
#               nœuds Scale Computing, pour détecter une saturation d'espace
#               disque avant qu'elle ne bloque la création de VM, les
#               snapshots ou la réplication. Repose sur le champ "value" de
#               l'API /rest/v1/Condition (condition.scribe*.lowCapacity,
#               condition.root.*.lowCapacity,
#               condition.scribe.rsd.<uuid>.atCapacity et
#               condition.capacity.restricted) — contrairement au champ
#               "isOK", qui n'indique que la validité du polling interne et
#               non l'état du défaut.
# Date        : 2026-12-23
# Version     : 1.6
# Usage       : ./check_scale_capacity.sh -H <ip_noeud> [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de la capacité avec seuils par défaut :
#   ./check_scale_capacity.sh -H 10.172.120.69
#
#   Avec timeout personnalisé :
#   ./check_scale_capacity.sh -H 10.172.120.69 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_capacity.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_capacity]=/usr/lib/nagios/plugins/check_scale_capacity.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_capacity -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_capacity : /usr/lib/nagios/plugins/check_scale_capacity.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_capacity!$HOSTADDRESS$
#
# =============================================================================
# NOTE SUR LE MAPPING DE GRAVITÉ :
#   Scale expose 3 niveaux (minor/major/crit) pour un état Nagios à 2 niveaux.
#   Mapping retenu : minor -> WARNING, major et crit -> CRITICAL.
#   condition.scribe.rsd.<uuid>.atCapacity et condition.capacity.restricted
#   sont toujours traités en CRITICAL (pas de déclinaison minor/major/crit ;
#   capacity.restricted = restriction globale déjà active : création de VM,
#   snapshots, clonage, import et réplication désactivés par Scale).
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
    echo "Périmètre : stockage scribe/scribeTier1, partition OS (root),"
    echo "            RSD à saturation, restriction globale de capacité"
    echo ""
    echo "Mapping de gravité : minor -> WARNING, major/crit -> CRITICAL"
    echo "                     atCapacity/capacity.restricted -> toujours CRITICAL"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Capacité de stockage normale"
    echo "  1 = WARNING  Capacité de stockage basse (minor)"
    echo "  2 = CRITICAL Capacité très basse/saturée (major/crit/atCapacity/restricted)"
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
# Condition de cluster recopiée sur chaque nœud : une copie non fiable (nœud
# éteint, par exemple) n'est retenue que si aucune copie fiable n'existe.
resultat=$(echo "$json" | jq -r '
    [.[] | select(.name | test("^condition\\.(scribe|scribeTier1|root)\\.(minor|major|crit)\\.lowCapacity$|^condition\\.scribe\\.rsd\\.[^.]+\\.atCapacity$|^condition\\.capacity\\.restricted$"))] as $conditions |
    if ($conditions | length) == 0 then
        "ERREUR_AUCUNE_CONDITION"
    else
        $conditions[] | . as $c | if .isOK == false and ([ $conditions[] | select(.name == $c.name and .isOK != false) ] | length) == 0 then "NON_FIABLE\u001f" + .name + "@" + (.nodeLANIP // "?") else (select(.value == true and .isOK != false) |
        (if (.name | test("\\.crit\\.lowCapacity$")) then "CRITICAL"
         elif (.name | test("\\.major\\.lowCapacity$")) then "CRITICAL"
         elif (.name | test("\\.minor\\.lowCapacity$")) then "WARNING"
         elif (.name | test("\\.atCapacity$")) then "CRITICAL"
         elif (.name == "condition.capacity.restricted") then "CRITICAL"
         else "UNKNOWN" end) + "|" + .name + "|" + .description
    ) end
    end
' 2>/dev/null)

non_fiables=$(grep '^NON_FIABLE' <<< "$resultat" | cut -d$'\x1f' -f2 | paste -sd, -)
resultat=$(grep -v '^NON_FIABLE' <<< "$resultat")

if [[ "$resultat" == "ERREUR_AUCUNE_CONDITION" ]]; then
    echo "UNKNOWN - Aucune condition de capacité trouvée dans la réponse API de ${ip_noeud}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" && -n "$non_fiables" ]]; then
    echo "UNKNOWN - État non vérifiable sur ${ip_noeud} : condition(s) non fiable(s) côté Scale (isOK=false) : ${non_fiables}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" ]]; then
    echo "OK - Capacité de stockage normale sur ${ip_noeud}"
    exit $STATE_OK
fi

# ── Détermination de l'état le plus grave parmi les conditions déclenchées ─
etat_final="WARNING"
code_final=$STATE_WARNING
if echo "$resultat" | grep -q "^CRITICAL|"; then
    etat_final="CRITICAL"
    code_final=$STATE_CRITICAL
fi

liste_defauts=$(echo "$resultat" | awk -F'|' '{print $2 ": " $3}' | paste -sd $'\x1f' - | sed 's/\x1f/ \/ /g')

echo "${etat_final} - Capacité de stockage en défaut sur ${ip_noeud} : ${liste_defauts}"
exit $code_final
