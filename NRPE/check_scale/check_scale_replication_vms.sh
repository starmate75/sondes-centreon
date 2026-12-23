#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_replication_vms.sh
# Description : Supervise la réplication des VMs Scale Computing. Ne vérifie
#               que les vraies VMs sources (sourceVirDomainUUID vide) : les
#               VMs cibles de réplication sont ignorées, ainsi que les VMs
#               listées dans VMS_EXCLUES. Remonte CRITICAL si une VM source
#               n'a aucune réplication configurée (VirDomainReplication) ou
#               si toutes ses réplications sont désactivées (enable = false).
# Date        : 2026-12-23
# Version     : 2.4
# Usage       : ./check_scale_replication_vms.sh -H <ip_cluster> [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de la réplication des VMs :
#   ./check_scale_replication_vms.sh -H 10.172.120.69
#
#   Avec timeout personnalisé :
#   ./check_scale_replication_vms.sh -H 10.172.120.69 -t 15
#
#   Note : la liste des VMs exclues est définie dans la constante VMS_EXCLUES
#   ci-dessous (VMs séparées par des espaces).
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_replication_vms.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_replication_vms]=/usr/lib/nagios/plugins/check_scale_replication_vms.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_replication_vms -a $HOSTADDRESS$
# =============================================================================

readonly CREDS_FILE="/etc/centreon/scale_credentials.conf"
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

# Liste des VMs à exclure de la supervision (séparées par des espaces)
readonly VMS_EXCLUES="uponscale"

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
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -t 15"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo "            Les VMs exclues sont définies dans la constante VMS_EXCLUES."
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Toutes les VMs sources vérifiées ont une réplication active"
    echo "  1 = WARNING  Aucune VM source à vérifier (toutes exclues ou aucune VM)"
    echo "  2 = CRITICAL Au moins une VM source sans réplication ou avec réplication désactivée"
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
    "https://${ip_cluster}/rest/v1/VirDomain" 2>/dev/null)
curl_exit=$?

if [[ $curl_exit -ne 0 || -z "$json" ]]; then
    detail_erreur=$(traduire_erreur_curl "$curl_exit")
    echo "UNKNOWN - API Scale injoignable sur ${ip_cluster} (curl exit: ${curl_exit} - ${detail_erreur})"
    exit $STATE_UNKNOWN
fi
verifier_reponse_api "$json" "${ip_cluster}" "VirDomain"

# ── Appel API REST Scale : réplications (enable = active ou non) ──────────
json_repl=$(curl -s -k --max-time "$timeout_api" --connect-timeout 5 \
    --config <(option_curl user "${UTILISATEUR_SCALE}:${MOT_DE_PASSE_SCALE}") \
    "https://${ip_cluster}/rest/v1/VirDomainReplication" 2>/dev/null)
curl_exit=$?

if [[ $curl_exit -ne 0 || -z "$json_repl" ]]; then
    detail_erreur=$(traduire_erreur_curl "$curl_exit")
    echo "UNKNOWN - API Scale (VirDomainReplication) injoignable sur ${ip_cluster} (curl exit: ${curl_exit} - ${detail_erreur})"
    exit $STATE_UNKNOWN
fi
verifier_reponse_api "$json_repl" "${ip_cluster}" "VirDomainReplication"

# ── Analyse de la réponse ──────────────────────────────────────────────────
nb_vms_total=$(echo "$json" | jq 'length' 2>/dev/null)
if [[ -z "$nb_vms_total" || "$nb_vms_total" == "null" ]]; then
    echo "UNKNOWN - Réponse API illisible depuis ${ip_cluster}"
    exit $STATE_UNKNOWN
fi
if [[ "$nb_vms_total" -eq 0 ]]; then
    echo "WARNING - Aucune VM trouvée sur ${ip_cluster}"
    exit $STATE_WARNING
fi

nb_critique=0
nb_ok=0
nb_ignorees=0
message_sortie=""

# Fonction : vérifie si une VM est dans la liste d'exclusion
est_exclue() {
    local nom=$1
    for vm_exclue in $VMS_EXCLUES; do
        [[ "$nom" == "$vm_exclue" ]] && return 0
    done
    return 1
}

# On ne garde que les vraies VMs sources : sourceVirDomainUUID vide
# Les VMs cibles de réplication (sourceVirDomainUUID non vide) sont ignorées.
# Réplications rattachées par VirDomainReplication.sourceDomainUUID (et non
# par VirDomain.replicationUUIDs, champ marqué INTERNAL dans le schéma) ;
# une réplication compte comme active si enable = true.
# Une ligne par VM : nom<US>état<US>nb réplications<US>nb actives.
while IFS=$'\x1f' read -r nom_vm etat_vm nb_replications nb_actives; do
    [[ -z "$nom_vm" ]] && continue
    if est_exclue "$nom_vm"; then
        ((nb_ignorees++))
        continue
    fi

    if [[ "$nb_replications" -eq 0 ]]; then
        ((nb_critique++))
        message_sortie+="$nom_vm ($etat_vm): pas de réplication / "
    elif [[ "$nb_actives" -eq 0 ]]; then
        ((nb_critique++))
        message_sortie+="$nom_vm ($etat_vm): réplication désactivée / "
    else
        ((nb_ok++))
    fi
done < <(echo "$json" | jq -r --slurpfile repl <(echo "$json_repl") '
    $repl[0] as $r
    | .[] | select((.sourceVirDomainUUID // "") == "") | .uuid as $u
    | [ $r[] | select(.sourceDomainUUID == $u) ] as $reps
    | [ .name, (.state // ""), ($reps | length | tostring), ([ $reps[] | select(.enable == true) ] | length | tostring) ]
    | join("\u001f")
' 2>/dev/null)

nb_verifiees=$((nb_ok + nb_critique))

if ((nb_verifiees == 0)); then
    echo "WARNING - Aucune VM source à vérifier sur ${ip_cluster} ($nb_ignorees exclue(s))"
    exit $STATE_WARNING
fi

if ((nb_critique > 0)); then
    echo "CRITICAL - $nb_critique VM(s) sans réplication active sur $nb_verifiees vérifiée(s) : ${message_sortie% / } | 'critique'=$nb_critique;0;0;0;$nb_verifiees"
    exit $STATE_CRITICAL
else
    echo "OK - Toutes les $nb_verifiees VM(s) vérifiée(s) ont une réplication active | 'critique'=0;0;0;0;$nb_verifiees"
    exit $STATE_OK
fi
