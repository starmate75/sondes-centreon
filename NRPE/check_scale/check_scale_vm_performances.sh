#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_vm_performances.sh
# Description : Détecte la contention du stockage Scale Computing par la
#               latence disque des VMs (/rest/v1/VirDomainStats) : latence
#               moyenne de lecture et d'écriture par disque virtuel
#               (meanRead/WriteLatencyMicroseconds). Pour chaque disque, la
#               fenêtre de mesure la plus longue (decaySeconds) est retenue.
#               Constaté sur HyperCore 9.6 : une seule fenêtre, decaySeconds
#               = 0, soit des valeurs instantanées : un pic isolé suffit à
#               dépasser un seuil, d'où un max_check_attempts d'au moins 3
#               côté Centreon. Les disques sous -i IOPS sont ignorés : sur
#               quelques opérations, une latence n'a pas de sens.
#               Perfdata de cluster : latence max, IOPS et débits cumulés.
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_scale_vm_performances.sh -H <ip_cluster> [-w <ms>] [-c <ms>] [-i <iops>] [-x <vm1,vm2>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (20 ms / 50 ms) :
#   ./check_scale_vm_performances.sh -H 10.172.120.69
#
#   Seuils plus stricts, disques à plus de 10 IOPS seulement :
#   ./check_scale_vm_performances.sh -H 10.172.120.69 -w 10 -c 30 -i 10
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_vm_performances.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_vm_performances]=/usr/lib/nagios/plugins/check_scale_vm_performances.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_vm_performances -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_vm_performances : /usr/lib/nagios/plugins/check_scale_vm_performances.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_vm_performances!$HOSTADDRESS$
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
    echo "Usage : $(basename "$0") -H <ip_cluster> [-w <ms>] [-c <ms>] [-i <iops>] [-x <vm1,vm2>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du cluster Scale Computing (obligatoire)"
    echo "  -w  Latence disque (lecture ou écriture) déclenchant le WARNING, en ms (défaut: 20)"
    echo "  -c  Idem pour le CRITICAL, en ms (défaut: 50)"
    echo "  -i  Activité minimale d'un disque pour évaluer sa latence, en IOPS (défaut: 1)"
    echo "  -x  VMs exclues, noms exacts séparés par des virgules (défaut: aucune)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -w 10 -c 30 -i 10"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Latence disque sous -w pour toutes les VMs actives"
    echo "  1 = WARNING  Au moins une VM au-delà de -w"
    echo "  2 = CRITICAL Au moins une VM au-delà de -c"
    echo "  3 = UNKNOWN  API injoignable, credentials manquants, ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_cluster=""
timeout_api=10
seuil_warning=20
seuil_critique=50
iops_minimum=1
vms_exclues=""

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:w:c:i:x:t:h" opt; do
    case $opt in
        H) ip_cluster="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
        i) iops_minimum="$OPTARG" ;;
        x) vms_exclues="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_cluster:-}" ]] && { echo "UNKNOWN - Adresse IP du cluster manquante (-H)"; exit $STATE_UNKNOWN; }
for valeur in "$seuil_warning" "$seuil_critique" "$iops_minimum"; do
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

# ── Appels API REST Scale ──────────────────────────────────────────────────
appeler_api "$ip_cluster" "VirDomain" json_vms
appeler_api "$ip_cluster" "VirDomainStats" json_stats

# ── Analyse ────────────────────────────────────────────────────────────────
# Ligne 1 : synthèse cluster — latence max (ms)<US>IOPS<US>lecture Kio/s<US>
# écriture Kio/s<US>nb VMs. Lignes suivantes, une par VM au-delà de -w :
# état (1/2)<US>nom<US>latence lecture (ms)<US>latence écriture (ms).
resultat=$(jq -rn --arg exclues "$vms_exclues" \
    --argjson w "$seuil_warning" --argjson c "$seuil_critique" --argjson imin "$iops_minimum" \
    --slurpfile vms <(echo "$json_vms") --slurpfile stats <(echo "$json_stats") '
    def arrondi: (. * 10 | round) / 10;
    ($exclues | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))) as $x |
    ($vms[0] | map({ (.uuid): .name }) | add // {}) as $nom_par_uuid |
    [ $stats[0][]
      | { nom: ($nom_par_uuid[.uuid] // .uuid),
          disques: [ (.vsdStats // [])[] | ((.rates // []) | max_by(.decaySeconds // 0)) | select(. != null) ] }
      | select((.nom | IN($x[])) | not)
      | . + { iops: ([ .disques[] | ((.millireadsPerSecond // 0) + (.milliwritesPerSecond // 0)) / 1000 ] | add // 0),
              lecture: ([ .disques[].readKibibytesPerSecond // 0 ] | add // 0),
              ecriture: ([ .disques[].writeKibibytesPerSecond // 0 ] | add // 0),
              actifs: [ .disques[] | select(((.millireadsPerSecond // 0) + (.milliwritesPerSecond // 0)) / 1000 >= $imin) ] }
      | . + { lat_l: ([ .actifs[].meanReadLatencyMicroseconds // 0 ] | max // 0 | . / 1000 | arrondi),
              lat_e: ([ .actifs[].meanWriteLatencyMicroseconds // 0 ] | max // 0 | . / 1000 | arrondi) } ] as $v |
    ([ ([ $v[] | [.lat_l, .lat_e] | max ] | max // 0), ([ $v[].iops ] | add // 0 | round),
       ([ $v[].lecture ] | add // 0 | round), ([ $v[].ecriture ] | add // 0 | round), ($v | length) ]
     | map(tostring) | join("\u001f")),
    ($v[] | ([.lat_l, .lat_e] | max) as $pire
          | select($pire >= $w)
          | [ (if $pire >= $c then 2 else 1 end | tostring), .nom, (.lat_l | tostring), (.lat_e | tostring) ] | join("\u001f"))
' 2>/dev/null)

if [[ $? -ne 0 || -z "$resultat" ]]; then
    echo "UNKNOWN - Réponse API illisible sur ${ip_cluster}"
    exit $STATE_UNKNOWN
fi

IFS=$'\x1f' read -r latence_max iops lecture ecriture nb_vms <<< "$(head -n1 <<< "$resultat")"
perfdata="'latence_max'=${latence_max}ms;${seuil_warning};${seuil_critique};0 'iops'=${iops};;;0 'lecture'=${lecture}KiB/s;;;0 'ecriture'=${ecriture}KiB/s;;;0"

etat_final=$STATE_OK
nb_lentes=0
details=""
while IFS=$'\x1f' read -r etat nom latence_lecture latence_ecriture; do
    [[ -z "$nom" ]] && continue
    (( nb_lentes++ ))
    (( etat > etat_final )) && etat_final=$etat
    details+="${nom} : lecture ${latence_lecture} ms, écriture ${latence_ecriture} ms / "
done < <(tail -n +2 <<< "$resultat")

case $etat_final in
    2) echo "CRITICAL - ${nb_lentes} VM(s) avec une latence disque excessive : ${details% / } | ${perfdata}" ;;
    1) echo "WARNING - ${nb_lentes} VM(s) avec une latence disque élevée : ${details% / } | ${perfdata}" ;;
    *) echo "OK - Latence disque max ${latence_max} ms sur ${nb_vms} VM(s), ${iops} IOPS (seuils ${seuil_warning}/${seuil_critique} ms) | ${perfdata}" ;;
esac
exit $etat_final
