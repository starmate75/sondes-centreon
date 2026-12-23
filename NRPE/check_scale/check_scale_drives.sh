#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_drives.sh
# Description : Supervise la santé des disques physiques des nœuds Scale
#               Computing (endpoint /rest/v1/Drive) : disque déclaré
#               défaillant (isHealthy), sorti du pool de stockage
#               (currentDisposition ≠ desiredDisposition), secteurs
#               réalloués, erreurs, température au regard du seuil propre à
#               chaque disque, système de fichiers du disque injoignable par
#               le stockage distribué (disks[].isReachable). Complète
#               check_scale_disks.sh, qui ne mesure que le remplissage.
#               /Drive renvoie les disques de tout le cluster : si -H est
#               l'IP LAN ou backplane d'un nœud, seuls ses disques sont
#               évalués ; avec l'IP du cluster, tous les disques le sont.
# Date        : 2026-12-23
# Version     : 1.3
# Usage       : ./check_scale_drives.sh -H <ip_noeud> [-r <réalloués_w>]
#                   [-R <réalloués_c>] [-e <erreurs_w>] [-m <marge_°C>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut :
#   ./check_scale_drives.sh -H 10.172.120.69
#
#   Seuils de secteurs réalloués personnalisés, compteur d'erreurs ignoré :
#   ./check_scale_drives.sh -H 10.172.120.69 -r 50 -R 500 -e 0
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_drives.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_drives]=/usr/lib/nagios/plugins/check_scale_drives.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_drives -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_drives : /usr/lib/nagios/plugins/check_scale_drives.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_drives!$HOSTADDRESS$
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
    echo "Usage : $(basename "$0") -H <ip_noeud> [-r <n>] [-R <n>] [-e <n>] [-m <°C>] [-t <timeout>]"
    echo ""
    echo "  -H  IP LAN ou backplane d'un nœud (ses disques), ou IP du cluster (tous les disques) — obligatoire"
    echo "  -r  Secteurs réalloués : seuil WARNING (défaut: 10)"
    echo "  -R  Secteurs réalloués : seuil CRITICAL (défaut: 100)"
    echo "  -e  Compteur d'erreurs du disque : seuil WARNING (défaut: 1 ; 0 = ignoré)"
    echo "  -m  Marge sous le seuil de température du disque déclenchant le WARNING, en °C (défaut: 5)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -r 50 -R 500 -e 0"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Tous les disques sont sains"
    echo "  1 = WARNING  Secteurs réalloués ou erreurs, température proche du seuil, disposition en transition"
    echo "  2 = CRITICAL Disque défaillant, sorti du pool, système de fichiers injoignable, trop de secteurs réalloués ou température au seuil"
    echo "  3 = UNKNOWN  API injoignable, credentials manquants, ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_noeud=""
timeout_api=10
realloues_warning=10
realloues_critique=100
erreurs_warning=1
marge_temperature=5

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:r:R:e:m:t:h" opt; do
    case $opt in
        H) ip_noeud="$OPTARG" ;;
        r) realloues_warning="$OPTARG" ;;
        R) realloues_critique="$OPTARG" ;;
        e) erreurs_warning="$OPTARG" ;;
        m) marge_temperature="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_noeud:-}" ]] && { echo "UNKNOWN - Adresse IP du nœud manquante (-H)"; exit $STATE_UNKNOWN; }
for seuil in "$realloues_warning" "$realloues_critique" "$erreurs_warning" "$marge_temperature"; do
    [[ "$seuil" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Seuil non entier : ${seuil}"; exit $STATE_UNKNOWN; }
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

# ── Appels API REST Scale ──────────────────────────────────────────────────
appeler_api "$ip_noeud" "Node" json_noeuds
appeler_api "$ip_noeud" "Drive" json_disques

# ── Analyse des disques ────────────────────────────────────────────────────
# Une ligne par disque : état (0/1/2)<US>IP du nœud<US>slot<US>numéro de
# série<US>température ("" si non mesurée)<US>motifs (séparés par « , »).
resultat=$(echo "$json_disques" | jq -r \
    --arg ip "$ip_noeud" \
    --argjson rw "$realloues_warning" --argjson rc "$realloues_critique" \
    --argjson ew "$erreurs_warning" --argjson marge "$marge_temperature" \
    --slurpfile noeuds <(echo "$json_noeuds") '
    ($noeuds[0] | map({ (.uuid): .lanIP }) | add // {}) as $ip_par_uuid |
    ([ $noeuds[0][] | select(.lanIP == $ip or .backplaneIP == $ip) | .uuid ]) as $cible |
    .[] | select(($cible | length) == 0 or (.nodeUUID | IN($cible[]))) |
    [
      (if .isHealthy == false then [2, "déclaré défaillant (isHealthy=false)"] else empty end),
      (if .currentDisposition == "OUT" and .desiredDisposition == "IN" then [2, "sorti du pool de stockage (OUT au lieu de IN)"]
       elif .currentDisposition == "UNKNOWN" then [1, "disposition inconnue"]
       elif .currentDisposition != .desiredDisposition then [1, "disposition en transition (\(.currentDisposition) → \(.desiredDisposition))"]
       else empty end),
      (if (.reallocatedSectors // 0) >= $rc then [2, "\(.reallocatedSectors) secteurs réalloués (seuil \($rc))"]
       elif (.reallocatedSectors // 0) >= $rw then [1, "\(.reallocatedSectors) secteurs réalloués (seuil \($rw))"]
       else empty end),
      (if $ew > 0 and (.errorCount // 0) >= $ew then [1, "\(.errorCount) erreur(s)"] else empty end),
      ((.disks // {}) | to_entries[] | select(.value.isReachable == false)
           | [2, "système de fichiers \(.value.fsName // .key) injoignable"]),
      (if .hasTemperature == true and .hasTemperatureThreshold == true and (.temperatureThreshold // 0) > 0 then
           (if .temperature >= .temperatureThreshold then [2, "\(.temperature)°C (seuil disque \(.temperatureThreshold)°C)"]
            elif .temperature >= (.temperatureThreshold - $marge) then [1, "\(.temperature)°C (seuil disque \(.temperatureThreshold)°C)"]
            else empty end)
       else empty end)
    ] as $defauts |
    [ (([ $defauts[][0] ] | max) // 0 | tostring),
      ($ip_par_uuid[.nodeUUID] // .nodeUUID // "?"),
      (.slot // "?" | tostring),
      (.serialNumber // "?"),
      (if .hasTemperature == true then (.temperature | tostring) else "" end),
      ([ $defauts[][1] ] | join(", ")) ]
    | join("\u001f")
' 2>/dev/null)

if [[ $? -ne 0 ]]; then
    echo "UNKNOWN - Réponse API illisible sur ${ip_noeud}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" ]]; then
    echo "UNKNOWN - Aucun disque trouvé dans la réponse API de ${ip_noeud}"
    exit $STATE_UNKNOWN
fi

etat_final=$STATE_OK
nb_disques=0
nb_defaut=0
temperature_max=""
details=""
while IFS=$'\x1f' read -r etat ip slot serie temperature motifs; do
    (( nb_disques++ ))
    if [[ -n "$temperature" ]] && [[ -z "$temperature_max" || "$temperature" -gt "$temperature_max" ]]; then
        temperature_max=$temperature
    fi
    (( etat == 0 )) && continue
    (( nb_defaut++ ))
    (( etat > etat_final )) && etat_final=$etat
    details+="nœud ${ip} slot ${slot} (${serie}) : ${motifs} / "
done <<< "$resultat"

perfdata="'disques_defaut'=${nb_defaut};;;0;${nb_disques}"
[[ -n "$temperature_max" ]] && perfdata+=" 'temperature_max'=${temperature_max};;;0"

case $etat_final in
    2) echo "CRITICAL - ${nb_defaut} disque(s) en défaut sur ${nb_disques} : ${details% / } | ${perfdata}" ;;
    1) echo "WARNING - ${nb_defaut} disque(s) à surveiller sur ${nb_disques} : ${details% / } | ${perfdata}" ;;
    *) echo "OK - ${nb_disques} disque(s) sain(s) (vu depuis ${ip_noeud}) | ${perfdata}" ;;
esac
exit $etat_final
