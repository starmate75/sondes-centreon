#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_materiel_noeuds.sh
# Description : Détecte une perte de matériel sur les nœuds Scale Computing
#               (/rest/v1/Node) : mémoire (memSize), cœurs (numCores),
#               threads (numThreads) ou disques (drives) en baisse, typiquement
#               une barrette mémoire ou un disque non détecté après un
#               redémarrage. Chaque nœud est comparé à ses propres valeurs de
#               référence, mémorisées par UUID dans un fichier d'état (-d) au
#               premier passage : la sonde fonctionne aussi sur un cluster de
#               nœuds hétérogènes. Une hausse (ajout de matériel) met la
#               référence à jour ; une baisse voulue (remplacement) s'acquitte
#               avec -R, qui réenregistre les valeurs actuelles.
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_scale_materiel_noeuds.sh -H <ip_cluster> [-m <pct>] [-d <répertoire>] [-R] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification (premier passage : enregistrement de la référence) :
#   ./check_scale_materiel_noeuds.sh -H 10.172.120.69
#
#   Après un remplacement de matériel voulu, réenregistrer la référence
#   (sous l'utilisateur de Centreon : un fichier d'état par utilisateur) :
#   sudo -u centreon-engine /usr/lib/centreon/plugins/check_scale_materiel_noeuds.sh -H 10.172.120.69 -R
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_materiel_noeuds.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_materiel_noeuds]=/usr/lib/nagios/plugins/check_scale_materiel_noeuds.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_materiel_noeuds -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_materiel_noeuds : /usr/lib/nagios/plugins/check_scale_materiel_noeuds.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_materiel_noeuds!$HOSTADDRESS$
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
    echo "Usage : $(basename "$0") -H <ip_cluster> [-m <pct>] [-d <répertoire>] [-R] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du cluster Scale Computing (obligatoire)"
    echo "  -m  Baisse de mémoire tolérée par rapport à la référence, en % (défaut: 1)"
    echo "  -d  Répertoire du fichier d'état des références (défaut: /var/tmp)"
    echo "  -R  Réenregistrer la référence avec les valeurs actuelles (après remplacement voulu)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -R"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Matériel identique à la référence (ou référence enregistrée)"
    echo "  1 = WARNING  Mémoire, cœurs, threads ou disques en baisse sur au moins un nœud"
    echo "  3 = UNKNOWN  API injoignable, fichier d'état non accessible, ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_cluster=""
timeout_api=10
tolerance_memoire=1
repertoire_etat="/var/tmp"
reinitialiser=false

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:m:d:Rt:h" opt; do
    case $opt in
        H) ip_cluster="$OPTARG" ;;
        m) tolerance_memoire="$OPTARG" ;;
        d) repertoire_etat="$OPTARG" ;;
        R) reinitialiser=true ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_cluster:-}" ]] && { echo "UNKNOWN - Adresse IP du cluster manquante (-H)"; exit $STATE_UNKNOWN; }
[[ "$tolerance_memoire" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Tolérance -m non entière : ${tolerance_memoire}"; exit $STATE_UNKNOWN; }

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
appeler_api "$ip_cluster" "Node" json

# ── Valeurs actuelles ──────────────────────────────────────────────────────
# Une ligne par nœud : uuid<TAB>IP<TAB>mémoire (octets)<TAB>cœurs<TAB>threads<TAB>disques.
actuel=$(echo "$json" | jq -r '.[] | [ .uuid, (.lanIP // "?"), (.memSize // 0), (.numCores // 0), (.numThreads // 0), (.drives // [] | length) ] | map(tostring) | join("\t")' 2>/dev/null)
if [[ $? -ne 0 || -z "$actuel" ]]; then
    echo "UNKNOWN - Aucun nœud trouvé dans la réponse API de ${ip_cluster}"
    exit $STATE_UNKNOWN
fi

# ── Références (fichier d'état, même format) ──────────────────────────────
# Un fichier par utilisateur : un lancement manuel (root, compte d'admin)
# ne crée pas un fichier que centreon-engine ne pourrait plus remplacer
# dans /var/tmp (répertoire sticky).
fichier_etat="${repertoire_etat}/check_scale_materiel_noeuds_${ip_cluster}_$(id -un).etat"
declare -A reference=()
if [[ "$reinitialiser" == false && -f "$fichier_etat" ]]; then
    while IFS=$'\t' read -r uuid ip memoire coeurs threads disques; do
        [[ -n "$uuid" ]] && reference[$uuid]="${memoire} ${coeurs} ${threads} ${disques}"
    done < "$fichier_etat"
fi

# Conversion en Go (une décimale) pour l'affichage, sans flottant bash
go() { echo "$(( $1 / 1073741824 )).$(( ($1 % 1073741824) * 10 / 1073741824 ))"; }

etat_final=$STATE_OK
details=""
nouveaux=0
contenu_etat=""
while IFS=$'\t' read -r uuid ip memoire coeurs threads disques; do
    if [[ -z "${reference[$uuid]:-}" ]]; then
        (( nouveaux++ ))
        contenu_etat+="${uuid}"$'\t'"${ip}"$'\t'"${memoire}"$'\t'"${coeurs}"$'\t'"${threads}"$'\t'"${disques}"$'\n'
        continue
    fi
    read -r ref_memoire ref_coeurs ref_threads ref_disques <<< "${reference[$uuid]}"
    motifs=""
    (( memoire * 100 < ref_memoire * (100 - tolerance_memoire) )) && motifs+="mémoire $(go "$memoire") Go au lieu de $(go "$ref_memoire") Go, "
    (( coeurs < ref_coeurs )) && motifs+="${coeurs} cœurs au lieu de ${ref_coeurs}, "
    (( threads < ref_threads )) && motifs+="${threads} threads au lieu de ${ref_threads}, "
    (( disques < ref_disques )) && motifs+="${disques} disque(s) au lieu de ${ref_disques}, "
    if [[ -n "$motifs" ]]; then
        etat_final=$STATE_WARNING
        details+="${ip} : ${motifs%, } / "
    fi
    # La référence ne baisse jamais d'elle-même (seul -R l'abaisse) ; une hausse est retenue
    contenu_etat+="${uuid}"$'\t'"${ip}"$'\t'"$(( memoire > ref_memoire ? memoire : ref_memoire ))"$'\t'"$(( coeurs > ref_coeurs ? coeurs : ref_coeurs ))"$'\t'"$(( threads > ref_threads ? threads : ref_threads ))"$'\t'"$(( disques > ref_disques ? disques : ref_disques ))"$'\n'
done <<< "$actuel"

if ! { printf '%s' "$contenu_etat" > "${fichier_etat}.tmp"; } 2>/dev/null || ! mv -f "${fichier_etat}.tmp" "$fichier_etat" 2>/dev/null; then
    echo "UNKNOWN - Fichier d'état non inscriptible : ${fichier_etat} (option -d)"
    exit $STATE_UNKNOWN
fi

nb_noeuds=$(wc -l <<< "$actuel")
if (( etat_final == STATE_WARNING )); then
    echo "WARNING - Matériel en baisse : ${details% / }"
    exit $STATE_WARNING
fi
if [[ "$reinitialiser" == true ]]; then
    echo "OK - Référence réenregistrée pour ${nb_noeuds} nœud(s)"
elif (( nouveaux > 0 )); then
    echo "OK - Référence enregistrée pour ${nouveaux} nouveau(x) nœud(s) sur ${nb_noeuds}"
else
    echo "OK - Matériel des ${nb_noeuds} nœud(s) conforme à la référence"
fi
exit $STATE_OK
