#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_backplane.sh
# Description : Détecte la condition "Backplane configuration needs to be
#               updated" (condition.backplane.config.needsUpdate) sur les
#               nœuds Scale Computing (/rest/v1/Condition). Tant qu'elle est
#               posée, la mise à jour HyperCore du nœud (SNUC) est impossible.
#               Scale la classe en sévérité INFO : check_scale_conditions.sh
#               l'ignore donc, d'où cette sonde dédiée. WARNING par défaut
#               (rien ne tombe, mais la mise à jour est bloquée), CRITICAL
#               avec -c. La sortie donne la date depuis laquelle la condition
#               est posée (lastSetTime).
#               L'API renvoyant tout le cluster, seul le nœud interrogé (IP =
#               IP LAN ou backplane) est évalué ; avec l'IP du cluster, tous
#               les nœuds le sont, et la sortie nomme le nœud en défaut.
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_scale_backplane.sh <ip_noeud> [-c] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification par défaut (WARNING si la condition est posée) :
#   ./check_scale_backplane.sh 10.172.120.69
#
#   Condition remontée en CRITICAL :
#   ./check_scale_backplane.sh 10.172.120.69 -c
#
#   Avec timeout personnalisé :
#   ./check_scale_backplane.sh 10.172.120.69 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_backplane.sh $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_backplane]=/usr/lib/nagios/plugins/check_scale_backplane.sh $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_backplane -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_backplane : /usr/lib/nagios/plugins/check_scale_backplane.sh $ARG1$
#   Commande Centreon :
#   check_scale_backplane!$HOSTADDRESS$
#
# =============================================================================

readonly CREDS_FILE="/etc/centreon/scale_credentials.conf"
readonly CONDITION="condition.backplane.config.needsUpdate"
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
    echo "Usage : $(basename "$0") <ip_noeud> [-c] [-t <timeout>]"
    echo ""
    echo "  <ip_noeud>  Adresse IP du nœud ou du cluster Scale Computing (obligatoire, premier argument)"
    echo "  -c  Remonter la condition en CRITICAL au lieu de WARNING"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") 10.172.120.69"
    echo "  $(basename "$0") 10.172.120.69 -c"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Configuration backplane à jour"
    echo "  1 = WARNING  Configuration backplane à mettre à jour (mise à jour HyperCore bloquée)"
    echo "  2 = CRITICAL Idem, avec -c"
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
    jq -e 'type == "array"' <<< "$reponse" &>/dev/null && return 0
    erreur=$(jq -r 'if type == "object" then (.error // empty) else empty end' <<< "$reponse" 2>/dev/null)
    echo "UNKNOWN - Erreur de l'API Scale (${endpoint}) sur ${cible} : ${erreur:-réponse inattendue, ni tableau JSON ni objet error}"
    exit $STATE_UNKNOWN
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_noeud=""
timeout_api=10
etat_defaut=$STATE_WARNING

# ── Parsing des arguments ──────────────────────────────────────────────────
# L'IP est le premier argument, sans option ; les options suivent.
[[ "${1:-}" == "-h" ]] && afficher_aide
if [[ -n "${1:-}" && "$1" != -* ]]; then
    ip_noeud=$1
    shift
fi

while getopts "t:ch" opt; do
    case $opt in
        t) timeout_api="$OPTARG" ;;
        c) etat_defaut=$STATE_CRITICAL ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_noeud:-}" ]] && { echo "UNKNOWN - Adresse IP du nœud manquante (premier argument)"; exit $STATE_UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'IP doit être le premier argument)"; exit $STATE_UNKNOWN; }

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
#
# Une ligne par nœud déclenché : ip<US>lastSetTime en secondes (séparateur
# 0x1f : un champ vide ne doit pas fusionner avec le suivant).
noeuds_en_defaut=$(echo "$json" | jq -r --arg ip "$ip_noeud" --arg cond "$CONDITION" '
    [.[] | select(.name == $cond)] as $toutes |
    if ($toutes | length) == 0 then "ERREUR_CONDITION_ABSENTE"
    else
        (if any($toutes[]; .nodeLANIP == $ip or .nodeBackplaneIP == $ip)
         then [ $toutes[] | select(.nodeLANIP == $ip or .nodeBackplaneIP == $ip) ]
         else $toutes end)[]
        | if .isOK == false then "NON_FIABLE\u001f" + (.nodeLANIP // "?")
          else (select(.value == true)
                | (.nodeLANIP // $ip) + "\u001f" + ((.lastSetTime // 0) / 1000 | floor | tostring))
          end
    end
' 2>/dev/null)

if [[ $? -ne 0 ]]; then
    echo "UNKNOWN - Réponse API illisible (JSON invalide) sur ${ip_noeud}"
    exit $STATE_UNKNOWN
fi

non_fiables=$(grep '^NON_FIABLE' <<< "$noeuds_en_defaut" | cut -d$'\x1f' -f2 | paste -sd, -)
noeuds_en_defaut=$(grep -v '^NON_FIABLE' <<< "$noeuds_en_defaut")

if [[ "$noeuds_en_defaut" == "ERREUR_CONDITION_ABSENTE" ]]; then
    echo "UNKNOWN - Condition ${CONDITION} introuvable dans la réponse API de ${ip_noeud}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$noeuds_en_defaut" && -n "$non_fiables" ]]; then
    echo "UNKNOWN - État non vérifiable sur ${ip_noeud} : condition non fiable côté Scale (isOK=false) sur nœud(s) ${non_fiables}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$noeuds_en_defaut" ]]; then
    echo "OK - Configuration backplane à jour sur ${ip_noeud} | 'noeuds_backplane_a_maj'=0;1;;0"
    exit $STATE_OK
fi

# ── Construction de la sortie ──────────────────────────────────────────────
details=()
nb_noeuds=0
while IFS=$'\x1f' read -r ip depuis; do
    (( nb_noeuds++ ))
    if [[ "${depuis:-0}" -gt 0 ]]; then
        details+=("${ip} (depuis le $(date -d "@${depuis}" '+%d/%m/%Y %H:%M' 2>/dev/null))")
    else
        details+=("${ip}")
    fi
done <<< "$noeuds_en_defaut"

sortie=$(printf '%s, ' "${details[@]}")
sortie=${sortie%, }
[[ $etat_defaut -eq $STATE_CRITICAL ]] && libelle="CRITICAL" || libelle="WARNING"

echo "${libelle} - Configuration backplane à mettre à jour sur nœud(s) ${sortie} - Mise à jour HyperCore impossible tant que la condition est posée | 'noeuds_backplane_a_maj'=${nb_noeuds};1;;0"
exit $etat_defaut
