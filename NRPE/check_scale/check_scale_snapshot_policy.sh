#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_snapshot_policy.sh
# Description : Vérifie que chaque VM (hors cibles de réplication) est bien
#               rattachée à la politique de snapshot attendue (par défaut :
#               Snapshots_Policy_Ansible). Nécessite de croiser deux
#               endpoints de l'API Scale :
#                 - /rest/v1/VirDomain, qui ne donne que l'UUID de la
#                   politique attachée à chaque VM (snapshotScheduleUUID)
#                 - /rest/v1/VirDomainSnapshotSchedule, qui résout cet UUID
#                   en nom lisible
#               L'UUID de la politique change d'un cluster/NUC à l'autre,
#               mais son nom reste stable — la comparaison se fait donc sur
#               le nom, pas sur l'UUID.
#               Les VMs cibles de réplication (sourceVirDomainUUID non vide)
#               sont ignorées : ce ne sont pas des VMs sources, leur politique
#               de snapshot n'est pas pertinente à vérifier.
#               Sur une VM qui a la bonne politique, un disque exclu des
#               snapshots (blockDevs[].disableSnapshotting) n'est pas protégé
#               alors que rien ne le signale : WARNING.
# Date        : 2026-12-23
# Version     : 2.5
# Usage       : ./check_scale_snapshot_policy.sh -H <ip_cluster> [-p <politique>] [-e <vms_exclues>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec la politique par défaut :
#   ./check_scale_snapshot_policy.sh -H 10.172.120.69
#
#   Avec un nom de politique différent :
#   ./check_scale_snapshot_policy.sh -H 10.172.120.69 -p "Autre_Politique"
#
#   En excluant certaines VMs (séparées par des virgules) :
#   ./check_scale_snapshot_policy.sh -H 10.172.120.69 -e "uponscale,vm-test"
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_snapshot_policy.sh -H $HOSTADDRESS$ -e "uponscale"
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_snapshot_policy]=/usr/lib/nagios/plugins/check_scale_snapshot_policy.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_snapshot_policy -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_snapshot_policy : /usr/lib/nagios/plugins/check_scale_snapshot_policy.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_snapshot_policy!$HOSTADDRESS$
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
    echo "Usage : $(basename "$0") -H <ip_cluster> [-p <politique>] [-e <vms_exclues>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du cluster Scale Computing (obligatoire)"
    echo "  -p  Nom de la politique de snapshot attendue (défaut: Snapshots_Policy_Ansible)"
    echo "  -e  Liste de VMs à exclure de la vérification, séparées par des virgules"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -p \"Autre_Politique\""
    echo "  $(basename "$0") -H 10.172.120.69 -e \"uponscale,vm-test\""
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Toutes les VMs sources vérifiées ont la bonne politique"
    echo "  1 = WARNING  Bonne politique, mais disque(s) exclu(s) des snapshots (disableSnapshotting)"
    echo "  2 = CRITICAL Au moins une VM source n'a pas la politique attendue"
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
politique_attendue="Snapshots_Policy_Ansible"
vms_exclues=""
timeout_api=10

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:p:e:t:h" opt; do
    case $opt in
        H) ip_cluster="$OPTARG" ;;
        p) politique_attendue="$OPTARG" ;;
        e) vms_exclues="$OPTARG" ;;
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

# ── Fonction : vérifie si une VM est dans la liste d'exclusion ────────────
est_exclue() {
    local nom=$1
    local IFS=','
    local vm_exclue
    for vm_exclue in $vms_exclues; do
        [[ "$nom" == "$vm_exclue" ]] && return 0
    done
    return 1
}

# ── Appel API REST Scale : politiques de snapshot (UUID -> nom) ──────────
json_schedules=$(curl -s -k --max-time "$timeout_api" --connect-timeout 5 \
    --config <(option_curl user "${UTILISATEUR_SCALE}:${MOT_DE_PASSE_SCALE}") \
    "https://${ip_cluster}/rest/v1/VirDomainSnapshotSchedule" 2>/dev/null)
curl_exit=$?

if [[ $curl_exit -ne 0 || -z "$json_schedules" ]]; then
    detail_erreur=$(traduire_erreur_curl "$curl_exit")
    echo "UNKNOWN - API Scale (VirDomainSnapshotSchedule) injoignable sur ${ip_cluster} (curl exit: ${curl_exit} - ${detail_erreur})"
    exit $STATE_UNKNOWN
fi
verifier_reponse_api "$json_schedules" "${ip_cluster}" "VirDomainSnapshotSchedule"

# ── Résolution de l'UUID de la politique attendue à partir de son nom ────
uuid_politique_attendue=$(echo "$json_schedules" | jq -r --arg nom "$politique_attendue" \
    '.[] | select(.name == $nom) | .uuid' 2>/dev/null)

if [[ -z "$uuid_politique_attendue" ]]; then
    echo "UNKNOWN - Politique \"${politique_attendue}\" introuvable dans VirDomainSnapshotSchedule sur ${ip_cluster}"
    exit $STATE_UNKNOWN
fi

# ── Appel API REST Scale : VMs ─────────────────────────────────────────────
json_vms=$(curl -s -k --max-time "$timeout_api" --connect-timeout 5 \
    --config <(option_curl user "${UTILISATEUR_SCALE}:${MOT_DE_PASSE_SCALE}") \
    "https://${ip_cluster}/rest/v1/VirDomain" 2>/dev/null)
curl_exit=$?

if [[ $curl_exit -ne 0 || -z "$json_vms" ]]; then
    detail_erreur=$(traduire_erreur_curl "$curl_exit")
    echo "UNKNOWN - API Scale (VirDomain) injoignable sur ${ip_cluster} (curl exit: ${curl_exit} - ${detail_erreur})"
    exit $STATE_UNKNOWN
fi
verifier_reponse_api "$json_vms" "${ip_cluster}" "VirDomain"

nb_vms_total=$(echo "$json_vms" | jq 'length' 2>/dev/null)
if [[ -z "$nb_vms_total" || "$nb_vms_total" -eq 0 ]]; then
    echo "WARNING - Aucune VM trouvée sur ${ip_cluster}"
    exit $STATE_WARNING
fi

# ── Analyse : ne garde que les vraies VMs sources (sourceVirDomainUUID vide) ─
nb_critique=0
nb_warning=0
nb_ok=0
nb_ignorees=0
message_sortie=""

while IFS='|' read -r nom_vm schedule_uuid_actuel disques_exclus; do
    [[ -z "$nom_vm" ]] && continue

    if est_exclue "$nom_vm"; then
        (( nb_ignorees++ ))
        continue
    fi

    if [[ "$schedule_uuid_actuel" == "$uuid_politique_attendue" ]]; then
        if [[ -n "$disques_exclus" ]]; then
            (( nb_warning++ ))
            message_sortie+="${nom_vm}: disque(s) exclu(s) des snapshots (${disques_exclus}) / "
        else
            (( nb_ok++ ))
        fi
        continue
    fi

    (( nb_critique++ ))
    if [[ -z "$schedule_uuid_actuel" ]]; then
        message_sortie+="${nom_vm}: aucune politique de snapshot / "
    else
        nom_politique_actuelle=$(echo "$json_schedules" | jq -r --arg u "$schedule_uuid_actuel" \
            '.[] | select(.uuid == $u) | .name' 2>/dev/null)
        [[ -z "$nom_politique_actuelle" ]] && nom_politique_actuelle="politique inconnue (${schedule_uuid_actuel})"
        message_sortie+="${nom_vm}: politique actuelle \"${nom_politique_actuelle}\" au lieu de \"${politique_attendue}\" / "
    fi
done < <(echo "$json_vms" | jq -r '.[] | select((.sourceVirDomainUUID // "") == "") | "\(.name)|\(.snapshotScheduleUUID // "")|\([ (.blockDevs // [])[] | select(.disableSnapshotting == true and ((.type // "") | IN("IDE_DISK", "SCSI_DISK", "VIRTIO_DISK"))) | (.name // "" | if . == "" then "slot ?" else . end) ] | join(", "))"' 2>/dev/null)

nb_verifiees=$((nb_ok + nb_warning + nb_critique))

if (( nb_verifiees == 0 )); then
    echo "WARNING - Aucune VM source à vérifier sur ${ip_cluster} (${nb_ignorees} exclue(s))"
    exit $STATE_WARNING
fi

if (( nb_critique > 0 )); then
    echo "CRITICAL - ${nb_critique} VM(s) sans la politique \"${politique_attendue}\" sur ${nb_verifiees} vérifiée(s) : ${message_sortie% / } | critique=${nb_critique};0;0;0;${nb_verifiees}"
    exit $STATE_CRITICAL
elif (( nb_warning > 0 )); then
    echo "WARNING - ${nb_warning} VM(s) avec disque(s) exclu(s) des snapshots sur ${nb_verifiees} vérifiée(s) : ${message_sortie% / } | critique=0;0;0;0;${nb_verifiees} 'vms_disques_exclus'=${nb_warning};;;0;${nb_verifiees}"
    exit $STATE_WARNING
else
    echo "OK - Toutes les ${nb_verifiees} VM(s) source(s) vérifiée(s) ont la politique \"${politique_attendue}\" | critique=0;0;0;0;${nb_verifiees}"
    exit $STATE_OK
fi
