#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_surallocation.sh
# Description : Mesure la surallocation (thin provisioning) du stockage d'un
#               cluster Scale Computing : somme des tailles logiques des
#               disques virtuels des VMs (VirDomainBlockDevice.capacity) au
#               regard de la capacité utilisable du pool. Capacité utilisable
#               = capacité brute des disques physiques en service (Drive,
#               currentDisposition IN) divisée par le facteur de réplication
#               (-r, 2 par défaut : chaque bloc est écrit sur deux nœuds).
#               Une surallocation forte ne se voit pas tant que les VMs
#               n'écrivent pas : le pool peut alors se remplir d'un coup.
#               Les lecteurs CD/disquette, NVRAM, vTPM et les disques en
#               lecture seule (montages de snapshot) sont exclus.
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_scale_surallocation.sh -H <ip_cluster> [-w <pct>] [-c <pct>] [-r <facteur>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (100 % / 150 %) :
#   ./check_scale_surallocation.sh -H 10.172.120.69
#
#   Surallocation tolérée jusqu'à 200 % :
#   ./check_scale_surallocation.sh -H 10.172.120.69 -w 180 -c 200
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_surallocation.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_surallocation]=/usr/lib/nagios/plugins/check_scale_surallocation.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_surallocation -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_surallocation : /usr/lib/nagios/plugins/check_scale_surallocation.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_surallocation!$HOSTADDRESS$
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
    echo "Usage : $(basename "$0") -H <ip_cluster> [-w <pct>] [-c <pct>] [-r <facteur>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du cluster Scale Computing (obligatoire)"
    echo "  -w  Taux de provisionnement (taille logique / capacité utilisable) déclenchant le WARNING, en % (défaut: 100)"
    echo "  -c  Idem pour le CRITICAL, en % (défaut: 150)"
    echo "  -r  Facteur de réplication du stockage (défaut: 2)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -w 180 -c 200"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Provisionnement sous le seuil -w"
    echo "  1 = WARNING  Provisionnement au-delà de -w"
    echo "  2 = CRITICAL Provisionnement au-delà de -c"
    echo "  3 = UNKNOWN  API injoignable, credentials manquants, ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_cluster=""
timeout_api=10
seuil_warning=100
seuil_critique=150
facteur_replication=2

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:w:c:r:t:h" opt; do
    case $opt in
        H) ip_cluster="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
        r) facteur_replication="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_cluster:-}" ]] && { echo "UNKNOWN - Adresse IP du cluster manquante (-H)"; exit $STATE_UNKNOWN; }
for valeur in "$seuil_warning" "$seuil_critique" "$facteur_replication"; do
    [[ "$valeur" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Valeur non entière : ${valeur}"; exit $STATE_UNKNOWN; }
done
(( facteur_replication >= 1 )) || { echo "UNKNOWN - Facteur de réplication invalide : ${facteur_replication}"; exit $STATE_UNKNOWN; }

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

# ── Appels API REST Scale ──────────────────────────────────────────────────
appeler_api "$ip_cluster" "VirDomainBlockDevice" json_blocs
appeler_api "$ip_cluster" "Drive" json_disques

# ── Calcul (en Go entiers) ─────────────────────────────────────────────────
# Sortie : provisionné<US>écrit<US>brut<US>utilisé brut<US>nb disques virtuels.
calcul=$(jq -rn --slurpfile blocs <(echo "$json_blocs") --slurpfile disques <(echo "$json_disques") '
    def go: . / 1073741824 | floor;
    [ $blocs[0][] | select((.type // "") | IN("IDE_DISK", "SCSI_DISK", "VIRTIO_DISK")) | select(.readOnly != true) ] as $b |
    [ $disques[0][] | select((.currentDisposition // "IN") == "IN") ] as $d |
    [ ([ $b[].capacity // 0 ] | add // 0 | go), ([ $b[].allocation // 0 ] | add // 0 | go),
      ([ $d[].capacityBytes // 0 ] | add // 0 | go), ([ $d[].usedBytes // 0 ] | add // 0 | go), ($b | length) ]
    | map(tostring) | join("\u001f")
' 2>/dev/null)

if [[ $? -ne 0 || -z "$calcul" ]]; then
    echo "UNKNOWN - Réponse API illisible sur ${ip_cluster}"
    exit $STATE_UNKNOWN
fi
IFS=$'\x1f' read -r provisionne ecrit brut utilise_brut nb_vdisques <<< "$calcul"

utilisable=$(( brut / facteur_replication ))
libre=$(( (brut - utilise_brut) / facteur_replication ))
if (( utilisable == 0 )); then
    echo "UNKNOWN - Capacité physique nulle ou disques introuvables sur ${ip_cluster}"
    exit $STATE_UNKNOWN
fi
taux=$(( provisionne * 100 / utilisable ))
reste_a_ecrire=$(( provisionne - ecrit ))

perfdata="'taux_provisionnement'=${taux}%;${seuil_warning};${seuil_critique};0 'provisionne_go'=${provisionne};;;0 'ecrit_go'=${ecrit};;;0 'utilisable_go'=${utilisable};;;0 'libre_go'=${libre};;;0"
message="${provisionne} Go provisionnés (${nb_vdisques} disques virtuels) pour ${utilisable} Go utilisables (facteur ${facteur_replication}), soit ${taux} %, ${ecrit} Go écrits, ${libre} Go libres"
(( reste_a_ecrire > libre )) && message+=" — si les VMs remplissaient leurs disques, il manquerait $(( reste_a_ecrire - libre )) Go"

if (( taux >= seuil_critique )); then
    echo "CRITICAL - Surallocation : ${message} | ${perfdata}"; exit $STATE_CRITICAL
elif (( taux >= seuil_warning )); then
    echo "WARNING - Surallocation : ${message} | ${perfdata}"; exit $STATE_WARNING
fi
echo "OK - ${message} | ${perfdata}"
exit $STATE_OK
