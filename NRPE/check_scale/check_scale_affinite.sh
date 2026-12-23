#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_affinite.sh
# Description : Vérifie que les VMs Scale Computing en marche tournent sur
#               leur nœud préféré (VirDomain.affinityStrategy). Cas typique :
#               VM restée sur le nœud de secours après une maintenance ou une
#               panne, laissant le cluster déséquilibré.
#                 - sur le nœud de secours (backupNodeUUID)       → WARNING
#                 - ailleurs, affinité souple                     → WARNING
#                 - ailleurs, affinité stricte (strictAffinity)   → CRITICAL
#               Les VMs sans nœud préféré ne sont pas évaluées.
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_scale_affinite.sh -H <ip_cluster> [-x <vm1,vm2>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de l'affinité des VMs :
#   ./check_scale_affinite.sh -H 10.172.120.69
#
#   En excluant des VMs :
#   ./check_scale_affinite.sh -H 10.172.120.69 -x vm-test
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_affinite.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_affinite]=/usr/lib/nagios/plugins/check_scale_affinite.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_affinite -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_affinite : /usr/lib/nagios/plugins/check_scale_affinite.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_affinite!$HOSTADDRESS$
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
    echo "Usage : $(basename "$0") -H <ip_cluster> [-x <vm1,vm2>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du cluster Scale Computing (obligatoire)"
    echo "  -x  VMs exclues, noms exacts séparés par des virgules (défaut: aucune)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -x vm-test"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Toutes les VMs avec nœud préféré y tournent"
    echo "  1 = WARNING  VM sur son nœud de secours, ou hors de son nœud préféré (affinité souple)"
    echo "  2 = CRITICAL VM hors de ses nœuds préféré et de secours malgré une affinité stricte"
    echo "  3 = UNKNOWN  API injoignable, credentials manquants, ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_cluster=""
timeout_api=10
vms_exclues=""

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:x:t:h" opt; do
    case $opt in
        H) ip_cluster="$OPTARG" ;;
        x) vms_exclues="$OPTARG" ;;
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

# ── Appels API REST Scale ──────────────────────────────────────────────────
appeler_api "$ip_cluster" "Node" json_noeuds
appeler_api "$ip_cluster" "VirDomain" json_vms

# ── Analyse ────────────────────────────────────────────────────────────────
# Ligne 1 : nombre de VMs évaluées. Lignes suivantes, une par VM hors de son
# nœud préféré : état (1/2)<US>nom<US>nœud actuel<US>nœud préféré<US>motif.
resultat=$(jq -rn --arg exclues "$vms_exclues" \
    --slurpfile noeuds <(echo "$json_noeuds") --slurpfile vms <(echo "$json_vms") '
    ($exclues | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))) as $x |
    ($noeuds[0] | map({ (.uuid): .lanIP }) | add // {}) as $ip |
    [ $vms[0][]
      | select((.state // "") | IN("RUNNING", "BLOCKED", "PAUSED"))
      | select((.affinityStrategy.preferredNodeUUID // "") != "")
      | select((.name | IN($x[])) | not) ] as $v |
    ($v | length | tostring),
    ($v[] | .affinityStrategy as $a
          | select(.nodeUUID != $a.preferredNodeUUID)
          | (if .nodeUUID == ($a.backupNodeUUID // "") then [1, "sur son nœud de secours"]
             elif $a.strictAffinity == true then [2, "hors de ses nœuds préféré et de secours (affinité stricte)"]
             else [1, "hors de son nœud préféré"] end) as $verdict
          | [ ($verdict[0] | tostring), .name, ($ip[.nodeUUID] // .nodeUUID // "?"),
              ($ip[$a.preferredNodeUUID] // $a.preferredNodeUUID), $verdict[1] ] | join("\u001f"))
' 2>/dev/null)

if [[ $? -ne 0 || -z "$resultat" ]]; then
    echo "UNKNOWN - Réponse API illisible sur ${ip_cluster}"
    exit $STATE_UNKNOWN
fi

nb_evaluees=$(head -n1 <<< "$resultat")
etat_final=$STATE_OK
nb_deplacees=0
details=""
while IFS=$'\x1f' read -r etat nom actuel prefere motif; do
    [[ -z "$nom" ]] && continue
    (( nb_deplacees++ ))
    (( etat > etat_final )) && etat_final=$etat
    details+="${nom} sur ${actuel} au lieu de ${prefere} — ${motif} / "
done < <(tail -n +2 <<< "$resultat")

perfdata="'vms_hors_affinite'=${nb_deplacees};;;0;${nb_evaluees}"
case $etat_final in
    2) echo "CRITICAL - ${nb_deplacees} VM(s) hors affinité sur ${nb_evaluees} : ${details% / } | ${perfdata}" ;;
    1) echo "WARNING - ${nb_deplacees} VM(s) hors de leur nœud préféré sur ${nb_evaluees} : ${details% / } | ${perfdata}" ;;
    *) echo "OK - ${nb_evaluees} VM(s) avec nœud préféré, toutes à leur place | ${perfdata}" ;;
esac
exit $etat_final
