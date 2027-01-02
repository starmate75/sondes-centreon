#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_vms.sh
# Description : Supervise l'état des VMs Scale Computing (endpoint
#               /rest/v1/VirDomain) : VM plantée (CRASHED), VM arrêtée alors
#               que sa disposition voulue est RUNNING, VM en pause ou encore
#               démarrée alors qu'elle devrait être arrêtée. L'état réel
#               (state) est comparé à l'état voulu (desiredDisposition) ; les
#               états transitoires de l'interface (uiState STARTING, STOPPING,
#               PAUSING, MIGRATING) ne déclenchent rien. Les VMs cibles de
#               réplication (sourceVirDomainUUID non vide) sont ignorées :
#               elles restent arrêtées par construction.
#               Contrôles optionnels sur les VMs en marche : agent invité
#               indisponible (-g : snapshots non cohérents, IP non remontée)
#               et carte réseau déconnectée (-n).
# Version     : 1.4
# Modif       : 1.4 : apostrophes échappées dans le filtre jq
# Usage       : ./check_scale_vms.sh -H <ip_cluster> [-x <vm1,vm2>] [-g] [-n] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de l'état des VMs :
#   ./check_scale_vms.sh -H 192.0.2.69
#
#   En excluant des VMs volontairement hors service :
#   ./check_scale_vms.sh -H 192.0.2.69 -x vm-test,vm-modele
#
#   Avec contrôle de l'agent invité et des cartes réseau :
#   ./check_scale_vms.sh -H 192.0.2.69 -g -n
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_vms.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_vms]=/usr/lib/nagios/plugins/check_scale_vms.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_vms -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_vms : /usr/lib/nagios/plugins/check_scale_vms.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_vms!$HOSTADDRESS$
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
    echo "Usage : $(basename "$0") -H <ip_cluster> [-x <vm1,vm2>] [-g] [-n] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du cluster Scale Computing (obligatoire)"
    echo "  -x  VMs exclues, noms exacts séparés par des virgules (défaut: aucune)"
    echo "  -g  WARNING si une VM en marche n'a pas d'agent invité disponible (guestAgentState)"
    echo "  -n  WARNING si une VM en marche a une carte réseau déconnectée"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 192.0.2.69"
    echo "  $(basename "$0") -H 192.0.2.69 -x vm-test,vm-modele"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Toutes les VMs sont dans leur état voulu (ou en transition)"
    echo "  1 = WARNING  VM en pause, en cours d'arrêt, ou démarrée alors qu'elle devrait être arrêtée, agent invité (-g), carte réseau (-n)"
    echo "  2 = CRITICAL VM plantée (CRASHED) ou arrêtée alors qu'elle devrait tourner"
    echo "  3 = UNKNOWN  API injoignable, credentials manquants, ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_cluster=""
timeout_api=10
vms_exclues=""
controle_agent=false
controle_reseau=false

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:x:gnt:h" opt; do
    case $opt in
        H) ip_cluster="$OPTARG" ;;
        x) vms_exclues="$OPTARG" ;;
        g) controle_agent=true ;;
        n) controle_reseau=true ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_cluster:-}" ]] && { echo "UNKNOWN - Adresse IP du cluster manquante (-H)"; exit $STATE_UNKNOWN; }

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
appeler_api "$ip_cluster" "VirDomain" json

# ── Analyse des VMs ────────────────────────────────────────────────────────
# Une ligne par VM vérifiée : état (0/1/2)<US>nom<US>state<US>motif.
# BLOCKED est un état libvirt « en attente de ressource » courant sur une VM
# peu active : il compte comme RUNNING.
resultat=$(echo "$json" | jq -r --arg exclues "$vms_exclues" --argjson agent "$controle_agent" --argjson reseau "$controle_reseau" '
    ($exclues | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))) as $x |
    .[] | select((.sourceVirDomainUUID // "") == "") | select((.name | IN($x[])) | not) |
    (.state // "") as $etat | (.desiredDisposition // "") as $voulu |
    (if (.uiState // "") | IN("STARTING", "STOPPING", "PAUSING", "MIGRATING") then [0, ""]
     elif $etat == "CRASHED" then [2, "VM plantée (CRASHED)"]
     elif $voulu == "RUNNING" then
         (if $etat | IN("RUNNING", "BLOCKED") then [0, ""]
          elif $etat == "SHUTOFF" then [2, "arrêtée alors qu\u2019elle devrait tourner"]
          elif $etat == "SHUTDOWN" then [1, "en cours d\u2019arrêt alors qu\u2019elle devrait tourner"]
          elif $etat == "PAUSED" then [1, "en pause alors qu\u2019elle devrait tourner"]
          else [1, "état inattendu \($etat)"] end)
     elif $voulu == "SHUTOFF" then
         (if $etat | IN("SHUTOFF", "SHUTDOWN") then [0, ""]
          else [1, "démarrée (\($etat)) alors qu\u2019elle devrait être arrêtée"] end)
     elif $voulu == "PAUSED" then
         (if $etat == "PAUSED" then [0, ""] else [1, "\($etat) alors qu\u2019elle devrait être en pause"] end)
     else [0, ""] end) as $verdict |
    ($etat | IN("RUNNING", "BLOCKED")) as $en_marche |
    ([ $verdict,
      (if $agent and $en_marche and (.guestAgentState // "") != "AVAILABLE" then [1, "agent invité \(.guestAgentState // "absent")"] else empty end),
      (if $reseau and $en_marche then ((.netDevs // [])[] | select(.connected == false) | [1, "carte réseau \(.macAddress // "?") déconnectée"]) else empty end)
    ] | map(select(.[1] != ""))) as $d |
    [ (([ $d[][0] ] | max) // 0 | tostring), .name, $etat, ([ $d[][1] ] | join(", ")) ] | join("\u001f")
' 2>/dev/null)

if [[ $? -ne 0 ]]; then
    echo "UNKNOWN - Réponse API illisible sur ${ip_cluster}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" ]]; then
    echo "WARNING - Aucune VM à vérifier sur ${ip_cluster} (cibles de réplication et exclusions écartées)"
    exit $STATE_WARNING
fi

etat_final=$STATE_OK
nb_vms=0
nb_running=0
nb_defaut=0
details=""
while IFS=$'\x1f' read -r etat nom etat_vm motif; do
    (( nb_vms++ ))
    [[ "$etat_vm" == "RUNNING" || "$etat_vm" == "BLOCKED" ]] && (( nb_running++ ))
    (( etat == 0 )) && continue
    (( nb_defaut++ ))
    (( etat > etat_final )) && etat_final=$etat
    details+="${nom} : ${motif} / "
done <<< "$resultat"

perfdata="'vms_defaut'=${nb_defaut};;;0;${nb_vms} 'vms_running'=${nb_running};;;0;${nb_vms}"

case $etat_final in
    2) echo "CRITICAL - ${nb_defaut} VM(s) en défaut sur ${nb_vms} : ${details% / } | ${perfdata}" ;;
    1) echo "WARNING - ${nb_defaut} VM(s) à surveiller sur ${nb_vms} : ${details% / } | ${perfdata}" ;;
    *) echo "OK - ${nb_vms} VM(s) dans leur état voulu (${nb_running} en marche) | ${perfdata}" ;;
esac
exit $etat_final
