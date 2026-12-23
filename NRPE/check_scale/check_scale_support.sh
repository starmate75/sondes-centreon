#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_support.sh
# Description : Supervise l'apparition de la condition "Support intervention
#               is required" sur les nœuds Scale Computing. Cette condition
#               est une alerte "parapluie" : Scale la déclenche sans toujours
#               préciser la cause dans son propre nom/description. La sonde
#               corrèle automatiquement les autres conditions déclenchées au
#               même instant (même lastSetTime) pour donner une piste de
#               cause racine (ex: condition.crash.mceFound pour une erreur
#               matérielle CPU/mémoire) directement dans la sortie Centreon.
#               Certaines causes connues et bénignes peuvent être rétrogradées
#               en WARNING (-w) ou ignorées (-i) ; aucune par défaut : une
#               coupure électrique (condition.crash.filesFound et
#               condition.crash.coreFound) reste CRITICAL, comme toute cause.
# Date        : 2026-12-23
# Version     : 1.11
# Usage       : ./check_scale_support.sh -H <ip_noeud> [-t <timeout>]
#                   [-w <conditions>] [-i <conditions>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification par défaut (toute cause corrélée => CRITICAL) :
#   ./check_scale_support.sh -H 10.172.120.69
#
#   Avec timeout personnalisé :
#   ./check_scale_support.sh -H 10.172.120.69 -t 15
#
#   Fichiers crash et core d'une coupure électrique rétrogradés en WARNING :
#   ./check_scale_support.sh -H 10.172.120.69 -w condition.crash.filesFound,condition.crash.coreFound
#
#   Fichier crash ignoré (OK) :
#   ./check_scale_support.sh -H 10.172.120.69 -i condition.crash.filesFound
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_support.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_support]=/usr/lib/nagios/plugins/check_scale_support.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_support -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_support : /usr/lib/nagios/plugins/check_scale_support.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_support!$HOSTADDRESS$
#
# =============================================================================
# NOTE : "Support intervention is required" est traité en CRITICAL, quelle que
# soit la sévérité WARNING renvoyée par l'API elle-même — une intervention
# support étant par nature une action humaine à traiter vite.
# Seule exception : TOUTES les conditions corrélées figurent dans -w ou -i.
# Une seule cause hors de ces listes, ou aucune cause corrélée => CRITICAL.
# Si une condition figure dans les deux listes, -i l'emporte.
#
# GET /rest/v1/Condition renvoie les conditions de TOUS les nœuds du cluster :
# si -H est l'IP LAN ou backplane d'un nœud, seul ce nœud est évalué ; sinon (IP du
# cluster) tous les nœuds le sont.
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
    echo "Usage : $(basename "$0") -H <ip_noeud> [-t <timeout>] [-w <conditions>] [-i <conditions>]"
    echo ""
    echo "  -H  Adresse IP du nœud Scale Computing (obligatoire)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -w  Conditions corrélées rétrogradées en WARNING, séparées par des virgules (défaut: aucune)"
    echo "  -i  Conditions corrélées ignorées (OK), séparées par des virgules (défaut: aucune)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -t 15"
    echo "  $(basename "$0") -H 10.172.120.69 -w condition.crash.filesFound"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Aucune intervention support requise, ou causes toutes ignorées (-i)"
    echo "  1 = WARNING  Intervention support requise, causes toutes listées dans -w / -i"
    echo "  2 = CRITICAL Intervention support requise (condition.support.required)"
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
ip_noeud=""
timeout_api=10
conditions_warning=""
conditions_ignorees=""

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:t:w:i:h" opt; do
    case $opt in
        H) ip_noeud="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        w) conditions_warning="$OPTARG" ;;
        i) conditions_ignorees="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_noeud:-}" ]] && { echo "UNKNOWN - Adresse IP du nœud manquante (-H)"; exit $STATE_UNKNOWN; }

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
# Pour chaque nœud où condition.support.required est posée, les autres
# conditions posées au même instant (même lastSetTime) sur ce nœud servent
# d'indice de cause racine (ex: condition.crash.mceFound pour une erreur
# matérielle), même si Scale les marque non-visibles (userVisible=false).
# Les conditions sans nodeUUID (portée cluster) sont rattachées à tous les nœuds.
#
# Une ligne par nœud déclenché : état<US>ip<US>causes, séparateur 0x1f
# (un champ vide ne doit pas fusionner avec le suivant).
resultat=$(echo "$json" | jq -r \
    --arg ip "$ip_noeud" \
    --arg warn "$conditions_warning" \
    --arg ign "$conditions_ignorees" '
    def liste($s): $s | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0));
    liste($warn) as $w | liste($ign) as $i |
    . as $toutes |
    [ $toutes[] | select(.name == "condition.support.required") ] as $sup |
    if ($sup | length) == 0 then "ERREUR_CONDITION_ABSENTE"
    else
        (if any($sup[]; .nodeLANIP == $ip or .nodeBackplaneIP == $ip) then [ $sup[] | select(.nodeLANIP == $ip or .nodeBackplaneIP == $ip) ] else $sup end)
        | .[] | if .isOK == false then "NON_FIABLE\u001f" + .name + "@" + (.nodeLANIP // "?") else (select(.value == true) | . as $s
        | [ $toutes[]
            | select(.value == true
                and .name != "condition.support.required"
                and ((.nodeUUID // "") == ($s.nodeUUID // "") or (.nodeUUID // "") == "")
                and (.lastSetTime | tostring) == ($s.lastSetTime | tostring))
            | . + { classe: (if (.name | IN($i[])) then "ignorée"
                             elif (.name | IN($w[])) then "warning"
                             else "critique" end) } ] as $causes
        | (if ($causes | length) == 0 then 2
           elif any($causes[]; .classe == "critique") then 2
           elif any($causes[]; .classe == "warning") then 1
           else 0 end) as $etat
        | [ ($etat | tostring),
            ($s.nodeLANIP // $ip),
            ([ $causes[] | .name + ": " + .description
                 + (if .classe == "critique" then "" else " (" + .classe + ")" end) ] | join(" / ")) ]
        | join("\u001f")
    ) end
    end
' 2>/dev/null)

if [[ $? -ne 0 ]]; then
    echo "UNKNOWN - Réponse API illisible (JSON invalide) sur ${ip_noeud}"
    exit $STATE_UNKNOWN
fi

non_fiables=$(grep '^NON_FIABLE' <<< "$resultat" | cut -d$'\x1f' -f2 | paste -sd, -)
resultat=$(grep -v '^NON_FIABLE' <<< "$resultat")

if [[ "$resultat" == "ERREUR_CONDITION_ABSENTE" ]]; then
    echo "UNKNOWN - Condition condition.support.required introuvable dans la réponse API de ${ip_noeud}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" && -n "$non_fiables" ]]; then
    echo "UNKNOWN - État non vérifiable sur ${ip_noeud} : condition(s) non fiable(s) côté Scale (isOK=false) : ${non_fiables}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" ]]; then
    echo "OK - Aucune intervention support requise sur ${ip_noeud}"
    exit $STATE_OK
fi

# ── Agrégation : l'état final est le pire des nœuds déclenchés ────────────
etat_final=$STATE_OK
details=()
while IFS=$'\x1f' read -r etat ip causes; do
    (( etat > etat_final )) && etat_final=$etat
    if [[ -n "$causes" ]]; then
        details+=("nœud ${ip} - Corrélé avec : ${causes}")
    else
        details+=("nœud ${ip} - Aucune condition corrélée trouvée, vérifier manuellement")
    fi
done <<< "$resultat"

sortie=$(printf '%s / ' "${details[@]}")
sortie=${sortie% / }

case $etat_final in
    2) echo "CRITICAL - Support intervention requise sur ${sortie}" ;;
    1) echo "WARNING - Support intervention requise (cause connue non bloquante) sur ${sortie}" ;;
    0) echo "OK - Support intervention signalée mais cause ignorée sur ${sortie}" ;;
esac
exit $etat_final
