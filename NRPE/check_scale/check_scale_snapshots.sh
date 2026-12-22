#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_snapshots.sh
# Description : Vérifie l'ancienneté des snapshots des VMs Scale Computing
# Date        : 2026-12-22
# Version     : 3.5
# Usage       : ./check_scale_snapshots.sh <ip_cluster> [-c <critical_days>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de l'ancienneté des snapshots :
#   ./check_scale_snapshots.sh 10.172.120.69
#
#   Avec seuil d'ancienneté personnalisé :
#   ./check_scale_snapshots.sh 10.172.120.69 -c 14 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_snapshots.sh $HOSTADDRESS$
# =============================================================================
readonly CREDS_FILE="/etc/centreon/scale_credentials.conf"
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3
# ── Fonctions ──────────────────────────────────────────────────────────────
afficher_aide() {
    echo "Usage : $(basename "$0") <ip_cluster> [-c <critical_days>] [-t <timeout>]"
    echo ""
    echo " <ip_cluster> Adresse IP du cluster Scale Computing (obligatoire, premier argument)"
    echo " -c Seuil CRITICAL : âge maximum des snapshots en jours (défaut: 6)"
    echo " -t Timeout des appels API REST en secondes (défaut: 10)"
    echo " -h Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo " $(basename "$0") 10.172.120.69"
    echo " $(basename "$0") 10.172.120.69 -c 14 -t 15"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo " 0 = OK Tous les snapshots sont récents ou aucun snapshot présent (état idéal)"
    echo " 2 = CRITICAL Au moins un snapshot dépasse le seuil de jours"
    echo " 3 = UNKNOWN API injoignable, credentials manquants, ou erreur inattendue"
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
critical_days=6          # ← Modifié
timeout_api=10
# ── Parsing des arguments ──────────────────────────────────────────────────
if [[ -n "${1:-}" && "$1" != -* ]]; then
    ip_cluster=$1
    shift
fi
while getopts ":c:t:h" opt; do
    case $opt in
        c) critical_days="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide ou incomplète : -${OPTARG} (l'adresse IP est le premier argument, sans option)"; exit $STATE_UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))
# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${ip_cluster:-}" ]] && { echo "UNKNOWN - Adresse IP du cluster manquante (premier argument)"; exit $STATE_UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $STATE_UNKNOWN; }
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
    -u "${UTILISATEUR_SCALE}:${MOT_DE_PASSE_SCALE}" \
    "https://${ip_cluster}/rest/v1/VirDomainSnapshot" 2>/dev/null)
curl_exit=$?
if [[ $curl_exit -ne 0 || -z "$json" ]]; then
    detail_erreur=$(traduire_erreur_curl "$curl_exit")
    echo "UNKNOWN - API Scale injoignable sur ${ip_cluster} (curl exit: ${curl_exit} - ${detail_erreur})"
    exit $STATE_UNKNOWN
fi
verifier_reponse_api "$json" "${ip_cluster}" "VirDomainSnapshot"
# ── Vérification que le tableau n'est pas vide ────────────────────────────
snap_count=$(echo "$json" | jq 'length' 2>/dev/null)
if [[ -z "$snap_count" || "$snap_count" -eq 0 ]]; then
    echo "OK - Aucun snapshot trouvé sur ${ip_cluster}"
    exit $STATE_OK
fi
# ── Analyse par VM ─────────────────────────────────────────────────────────
# Regroupement par domainUUID (le nom d'une VM n'est pas garanti unique).
# Seuls les snapshots à l'état CREATED comptent : CREATING n'est pas terminé,
# DELETING est en cours de suppression. Une VM sans snapshot CREATED est
# traitée comme une VM sans snapshot (OK, cf. aide).
# Un snapshot garde le nom que portait la VM à sa création : le nom affiché
# est celui du snapshot le plus récent, donc le nom actuel après un renommage.
# Une ligne par VM : nom<US>timestamp du dernier snapshot CREATED.
current_ts=$(date +%s)
status_crit=0
output=""
while IFS=$'\x1f' read -r vm last_ts; do
    [[ -z "$vm" ]] && continue
    if [[ -z "$last_ts" || "$last_ts" -eq 0 ]]; then
        (( status_crit++ ))
        output+="${vm}: aucun snapshot valide / "
        continue
    fi
    age_days=$(( (current_ts - last_ts) / 86400 ))
    if (( age_days > critical_days )); then
        (( status_crit++ ))
        output+="${vm}: dernier snapshot il y a ${age_days} jours (seuil: ${critical_days}j) / "
    else
        output+="${vm}: OK (dernier snapshot il y a ${age_days}j) / "
    fi
done < <(echo "$json" | jq -r '
    [ .[] | select(.state == "CREATED") ]
    | group_by(.domainUUID // .domain.uuid)[]
    | sort_by(.timestamp // 0)
    | [ (.[-1].domain.name // .[-1].domainUUID // "VM inconnue"),
        ([ .[].timestamp // 0 ] | max // 0 | tostring) ]
    | join("\u001f")
' 2>/dev/null)
if (( status_crit > 0 )); then
    echo "CRITICAL - ${status_crit} VM(s) sans snapshot récent : ${output% / } | 'vms_en_retard'=${status_crit};1;1;0"
    exit $STATE_CRITICAL
else
    echo "OK - Tous les snapshots sont récents (seuil: ${critical_days}j) | 'vms_en_retard'=0;1;1;0"
    exit $STATE_OK
fi
