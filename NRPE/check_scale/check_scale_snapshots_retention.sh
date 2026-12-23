#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_snapshots_retention.sh
# Description : Détecte les fuites de stockage par snapshots Scale Computing
#               (/rest/v1/VirDomainSnapshot) :
#                 - snapshots manuels (USER) ou de support (SUPPORT) plus
#                   vieux que -w / -c jours : oubliés, ils figent l'espace ;
#                 - snapshots automatiques dont la date d'expiration locale
#                   (localRetainUntilTimestamp) est dépassée de plus de -g
#                   heures : le nettoyage ne se fait plus → WARNING ;
#                 - optionnel (-n) : plus de N snapshots sur une même VM.
#               Complète check_scale_snapshots.sh, qui signale tout snapshot
#               de plus de 6 jours. Les snapshots en cours de
#               suppression (DELETING) et ceux des VMs cibles de réplication
#               (rétention pilotée par le cluster source) sont ignorés.
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_scale_snapshots_retention.sh -H <ip_cluster> [-w <jours>] [-c <jours>]
#                   [-g <heures>] [-n <nb>] [-x <vm1,vm2>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Seuils par défaut (snapshots manuels : 30 j / 90 j) :
#   ./check_scale_snapshots_retention.sh -H 10.172.120.69
#
#   Avec un plafond de 50 snapshots par VM :
#   ./check_scale_snapshots_retention.sh -H 10.172.120.69 -n 50
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_snapshots_retention.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_snapshots_retention]=/usr/lib/nagios/plugins/check_scale_snapshots_retention.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_snapshots_retention -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_snapshots_retention : /usr/lib/nagios/plugins/check_scale_snapshots_retention.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_snapshots_retention!$HOSTADDRESS$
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
    echo "Usage : $(basename "$0") -H <ip_cluster> [-w <jours>] [-c <jours>] [-g <heures>] [-n <nb>] [-x <vm1,vm2>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du cluster Scale Computing (obligatoire)"
    echo "  -w  Âge d'un snapshot manuel/support déclenchant le WARNING, en jours (défaut: 30)"
    echo "  -c  Idem pour le CRITICAL, en jours (défaut: 90 ; 0 = jamais CRITICAL)"
    echo "  -g  Délai de grâce après expiration d'un snapshot automatique, en heures (défaut: 24)"
    echo "  -n  Nombre de snapshots par VM déclenchant le WARNING (défaut: 0 = non contrôlé)"
    echo "  -x  VMs exclues, noms exacts séparés par des virgules (défaut: aucune)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -n 50"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Aucun snapshot oublié ni expiré"
    echo "  1 = WARNING  Snapshot manuel > -w jours, snapshot automatique expiré non supprimé, ou VM > -n snapshots"
    echo "  2 = CRITICAL Snapshot manuel > -c jours"
    echo "  3 = UNKNOWN  API injoignable, credentials manquants, ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_cluster=""
timeout_api=10
seuil_warning=30
seuil_critique=90
grace=24
max_par_vm=0
vms_exclues=""

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:w:c:g:n:x:t:h" opt; do
    case $opt in
        H) ip_cluster="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
        g) grace="$OPTARG" ;;
        n) max_par_vm="$OPTARG" ;;
        x) vms_exclues="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_cluster:-}" ]] && { echo "UNKNOWN - Adresse IP du cluster manquante (-H)"; exit $STATE_UNKNOWN; }
for valeur in "$seuil_warning" "$seuil_critique" "$grace" "$max_par_vm"; do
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
appeler_api "$ip_cluster" "VirDomainSnapshot" json

# ── Analyse ────────────────────────────────────────────────────────────────
# Ligne 1 : nb snapshots<US>nb manuels<US>âge du plus vieux manuel (j).
# Lignes suivantes, une par défaut : état (1/2)<US>message.
resultat=$(echo "$json" | jq -r --arg exclues "$vms_exclues" \
    --argjson maintenant "$(date +%s)" --argjson w "$seuil_warning" --argjson c "$seuil_critique" \
    --argjson grace "$grace" --argjson max "$max_par_vm" '
    def secondes: if . == null then 0 elif . > 100000000000 then (. / 1000 | floor) else . end;
    def jours: (($maintenant - (. | secondes)) / 86400 | floor);
    ($exclues | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))) as $x |
    [ .[] | select((.state // "") != "DELETING")
          | select((.domain.sourceVirDomainUUID // "") == "")
          | . + { vm: (.domain.name // .domainUUID // "VM inconnue") }
          | select((.vm | IN($x[])) | not) ] as $s |
    [ $s[] | select((.type // "") | IN("USER", "SUPPORT")) | . + { age: (.timestamp | jours) } ] as $manuels |
    ([ ($s | length), ($manuels | length), ([ $manuels[].age ] | max // 0) ] | map(tostring) | join("\u001f")),
    ($manuels[] | select(.age >= $w)
        | [ (if $c > 0 and .age >= $c then 2 else 1 end | tostring),
            "\(.vm) : snapshot \(.type) de \(.age) j\(if (.label // "") != "" then " (\(.label))" else "" end)" ] | join("\u001f")),
    ([ $s[] | select(.type == "AUTOMATED" and (.localRetainUntilTimestamp | secondes) > 0
                     and ($maintenant - (.localRetainUntilTimestamp | secondes)) > $grace * 3600) ]
     | group_by(.vm)[]
     | [ "1", "\(.[0].vm) : \(length) snapshot(s) automatique(s) expiré(s) non supprimé(s), le plus ancien depuis \([ .[].localRetainUntilTimestamp | jours ] | max) j" ] | join("\u001f")),
    (if $max > 0 then ($s | group_by(.vm)[] | select(length > $max)
        | [ "1", "\(.[0].vm) : \(length) snapshots (plafond \($max))" ] | join("\u001f")) else empty end)
' 2>/dev/null)

if [[ $? -ne 0 || -z "$resultat" ]]; then
    echo "UNKNOWN - Réponse API illisible sur ${ip_cluster}"
    exit $STATE_UNKNOWN
fi

IFS=$'\x1f' read -r nb_snapshots nb_manuels age_max <<< "$(head -n1 <<< "$resultat")"
etat_final=$STATE_OK
nb_defauts=0
details=""
while IFS=$'\x1f' read -r etat message; do
    [[ -z "$message" ]] && continue
    (( nb_defauts++ ))
    (( etat > etat_final )) && etat_final=$etat
    details+="${message} / "
done < <(tail -n +2 <<< "$resultat")

seuil_critique_perf=$seuil_critique
(( seuil_critique == 0 )) && seuil_critique_perf=""
perfdata="'snapshots'=${nb_snapshots};;;0 'snapshots_manuels'=${nb_manuels};;;0 'age_max_manuel_j'=${age_max};${seuil_warning};${seuil_critique_perf};0"

case $etat_final in
    2) echo "CRITICAL - ${nb_defauts} anomalie(s) de rétention : ${details% / } | ${perfdata}" ;;
    1) echo "WARNING - ${nb_defauts} anomalie(s) de rétention : ${details% / } | ${perfdata}" ;;
    *) echo "OK - ${nb_snapshots} snapshot(s), dont ${nb_manuels} manuel(s), aucun oublié ni expiré | ${perfdata}" ;;
esac
exit $etat_final
