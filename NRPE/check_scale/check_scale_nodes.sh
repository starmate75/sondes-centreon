#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_nodes.sh
# Description : Supervise l'état des nœuds Scale Computing : réseau
#               (networkStatus ONLINE/OFFLINE), mise en maintenance ou
#               évacuation (currentDisposition ≠ IN), virtualisation
#               indisponible (virtualizationOnline) et refus des VMs
#               (allowRunningVMs). Un nœud ONLINE mais évacué ne peut plus
#               héberger de VM : la redondance du cluster est réduite.
# Version     : 4.3
# Modif       : 4.3 : apostrophes échappées dans le filtre jq
# Usage       : ./check_scale_nodes.sh -H <ip_cluster> [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de l'état des nœuds :
#   ./check_scale_nodes.sh -H 192.0.2.69
#
#   Avec timeout personnalisé :
#   ./check_scale_nodes.sh -H 192.0.2.69 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_nodes.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_nodes]=/usr/lib/nagios/plugins/check_scale_nodes.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_nodes -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_nodes : /usr/lib/nagios/plugins/check_scale_nodes.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_nodes!$HOSTADDRESS$
#
# =============================================================================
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
    echo "Usage : $(basename "$0") -H <ip_cluster> [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du cluster Scale Computing (obligatoire)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 192.0.2.69"
    echo "  $(basename "$0") -H 192.0.2.69 -t 15"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Tous les nœuds sont ONLINE et en service"
    echo "  1 = WARNING  Nœud en maintenance/évacué, virtualisation indisponible ou refusant les VMs"
    echo "  2 = CRITICAL Au moins un nœud est OFFLINE"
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
ip_cluster=""
timeout_api=10

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:t:h" opt; do
    case $opt in
        H) ip_cluster="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_cluster:-}" ]] && { echo "UNKNOWN - Adresse IP du cluster manquante (-H)"; exit $STATE_UNKNOWN; }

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
    "https://${ip_cluster}/rest/v1/Node" 2>/dev/null)
curl_exit=$?

if [[ $curl_exit -ne 0 || -z "$json" ]]; then
    detail_erreur=$(traduire_erreur_curl "$curl_exit")
    echo "UNKNOWN - API Scale injoignable sur ${ip_cluster} (curl exit: ${curl_exit} - ${detail_erreur})"
    exit $STATE_UNKNOWN
fi
verifier_reponse_api "$json" "${ip_cluster}" "Node"

# ── Analyse de la réponse ──────────────────────────────────────────────────
# Par nœud :
#   networkStatus ≠ ONLINE                                    → CRITICAL
#   currentDisposition ≠ IN (maintenance, évacuation, retrait) → WARNING
#   supportsVirtualization et virtualizationOnline = false    → WARNING
#   allowRunningVMs = false (le nœud refuse les VMs)          → WARNING
# Une ligne par nœud : état (0/1/2)<US>IP<US>networkStatus<US>motifs.
resultat=$(echo "$json" | jq -r '
    .[] |
    [
      (if (.networkStatus // "") != "ONLINE" then [2, "réseau \(.networkStatus // "inconnu")"] else empty end),
      (if (.currentDisposition // "IN") != "IN" then
           (if .currentDisposition == .desiredDisposition then [1, "en maintenance (\(.currentDisposition))"]
            else [1, "disposition \(.currentDisposition) → \(.desiredDisposition // "?")"] end)
       elif (.desiredDisposition // "IN") != "IN" then [1, "sortie demandée (\(.desiredDisposition))"]
       else empty end),
      (if .supportsVirtualization == true and .virtualizationOnline == false then [1, "virtualisation indisponible"] else empty end),
      (if .allowRunningVMs == false then [1, "n\u2019accepte plus de VM (allowRunningVMs=false)"] else empty end)
    ] as $defauts |
    [ (([ $defauts[][0] ] | max) // 0 | tostring), (.lanIP // "?"), (.networkStatus // ""), ([ $defauts[][1] ] | join(", ")) ]
    | join("\u001f")
' 2>/dev/null)

if [[ $? -ne 0 || -z "$resultat" ]]; then
    echo "UNKNOWN - Aucun nœud trouvé dans la réponse API de ${ip_cluster}"
    exit $STATE_UNKNOWN
fi

etat_final=$STATE_OK
total=0
nb_offline=0
nb_defaut=0
details=""
while IFS=$'\x1f' read -r etat ip statut_reseau motifs; do
    (( total++ ))
    [[ "$statut_reseau" != "ONLINE" ]] && (( nb_offline++ ))
    (( etat == 0 )) && continue
    (( nb_defaut++ ))
    (( etat > etat_final )) && etat_final=$etat
    details+="${ip} : ${motifs} / "
done <<< "$resultat"

perfdata="'nodes_offline'=${nb_offline};1;1;0;${total} 'nodes_defaut'=${nb_defaut};;;0;${total}"

case $etat_final in
    2) echo "CRITICAL - ${nb_defaut} nœud(s) en défaut sur ${total} : ${details% / } | ${perfdata}" ;;
    1) echo "WARNING - ${nb_defaut} nœud(s) hors service normal sur ${total} : ${details% / } | ${perfdata}" ;;
    *) echo "OK - Tous les ${total} nœuds sont ONLINE et en service | ${perfdata}" ;;
esac
exit $etat_final
