#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_capacite_ha.sh
# Description : Vérifie que le cluster Scale Computing peut perdre un nœud
#               sans laisser de VM sans place (tolérance N-1 en mémoire).
#               Besoin = mémoire réservée (VirDomain.mem) des VMs en marche
#               ou en pause. Capacité N-1 = somme, sur les nœuds en service
#               (currentDisposition IN, virtualizationOnline), de la mémoire
#               installée moins la mémoire système (systemMemUsageBytes),
#               dont on retire le plus gros nœud. Approximation par somme :
#               la répartition réelle des VMs sur les nœuds restants
#               (fragmentation) n'est pas simulée.
# Date        : 2026-12-23
# Version     : 1.1
# Usage       : ./check_scale_capacite_ha.sh -H <ip_cluster> [-w <pct>] [-c <pct>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (90 % / 100 % de la capacité N-1) :
#   ./check_scale_capacite_ha.sh -H 10.172.120.69
#
#   Marge de sécurité plus large :
#   ./check_scale_capacite_ha.sh -H 10.172.120.69 -w 80 -c 95
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_capacite_ha.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_capacite_ha]=/usr/lib/nagios/plugins/check_scale_capacite_ha.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_capacite_ha -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_capacite_ha : /usr/lib/nagios/plugins/check_scale_capacite_ha.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_capacite_ha!$HOSTADDRESS$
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
    echo "Usage : $(basename "$0") -H <ip_cluster> [-w <pct>] [-c <pct>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du cluster Scale Computing (obligatoire)"
    echo "  -w  Taux d'occupation de la capacité N-1 déclenchant le WARNING, en % (défaut: 90)"
    echo "  -c  Idem pour le CRITICAL, en % (défaut: 100 = la perte d'un nœud ne laisse pas la place)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -w 80 -c 95"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       La perte du plus gros nœud laisse assez de mémoire aux VMs"
    echo "  1 = WARNING  Marge N-1 sous le seuil -w"
    echo "  2 = CRITICAL Perte d'un nœud = VMs sans place, ou un seul nœud en service"
    echo "  3 = UNKNOWN  API injoignable, credentials manquants, ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_cluster=""
timeout_api=10
seuil_warning=90
seuil_critique=100

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:w:c:t:h" opt; do
    case $opt in
        H) ip_cluster="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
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

# ── Appels API REST Scale ──────────────────────────────────────────────────
appeler_api "$ip_cluster" "Node" json_noeuds
appeler_api "$ip_cluster" "VirDomain" json_vms

# ── Calcul de la tolérance N-1 ─────────────────────────────────────────────
# Sortie : nb nœuds en service<US>besoin (octets)<US>capacité totale<US>
# capacité N-1<US>IP du plus gros nœud.
calcul=$(jq -rn --slurpfile noeuds <(echo "$json_noeuds") --slurpfile vms <(echo "$json_vms") '
    [ $noeuds[0][]
      | select((.currentDisposition // "IN") == "IN" and .virtualizationOnline != false and (.networkStatus // "ONLINE") == "ONLINE")
      | { ip: (.lanIP // "?"), dispo: ((.memSize // 0) - (.systemMemUsageBytes // 0)) } ] as $en_service |
    ([ $vms[0][] | select((.state // "") | IN("RUNNING", "BLOCKED", "PAUSED")) | (.mem // 0) ] | add // 0) as $besoin |
    ([ $en_service[].dispo ] | add // 0) as $total |
    ($en_service | max_by(.dispo) // { ip: "?", dispo: 0 }) as $plus_gros |
    [ ($en_service | length), $besoin, $total, ($total - $plus_gros.dispo), $plus_gros.ip ] | map(tostring) | join("\u001f")
' 2>/dev/null)

if [[ $? -ne 0 || -z "$calcul" ]]; then
    echo "UNKNOWN - Réponse API illisible sur ${ip_cluster}"
    exit $STATE_UNKNOWN
fi
IFS=$'\x1f' read -r nb_en_service besoin capacite_totale capacite_n1 plus_gros <<< "$calcul"

# Conversion en Go (entier) pour l'affichage et la perfdata
go() { echo $(( $1 / 1073741824 )); }
besoin_go=$(go "$besoin"); totale_go=$(go "$capacite_totale"); n1_go=$(go "$capacite_n1")

if (( nb_en_service == 0 )); then
    echo "CRITICAL - Aucun nœud en service sur ${ip_cluster}"
    exit $STATE_CRITICAL
fi
if (( nb_en_service == 1 )); then
    echo "CRITICAL - Un seul nœud en service : aucune tolérance à la perte d'un nœud (besoin ${besoin_go} Go) | 'besoin_go'=${besoin_go};;;0 'capacite_n1_go'=0;;;0 'taux_n1'=100%;${seuil_warning};${seuil_critique};0"
    exit $STATE_CRITICAL
fi

taux=$(( capacite_n1 > 0 ? besoin * 100 / capacite_n1 : 100 ))
perfdata="'besoin_go'=${besoin_go};;;0;${totale_go} 'capacite_n1_go'=${n1_go};;;0;${totale_go} 'taux_n1'=${taux}%;${seuil_warning};${seuil_critique};0"
message="VMs actives : ${besoin_go} Go réservés ; sans le nœud ${plus_gros} il reste ${n1_go} Go sur ${totale_go} Go (${nb_en_service} nœuds en service), soit ${taux} % de la capacité N-1"

if (( taux >= seuil_critique )); then
    echo "CRITICAL - Perte d'un nœud non tolérée : ${message} | ${perfdata}"; exit $STATE_CRITICAL
elif (( taux >= seuil_warning )); then
    echo "WARNING - Marge N-1 faible : ${message} | ${perfdata}"; exit $STATE_WARNING
fi
echo "OK - Perte d'un nœud tolérée : ${message} | ${perfdata}"
exit $STATE_OK
