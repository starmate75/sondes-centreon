#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_scale_replication_retard.sh
# Description : Supervise le retard de réplication des VMs Scale Computing
#               (RPO effectif) : âge du dernier snapshot entièrement répliqué
#               vers le cluster distant, par réplication active
#               (VirDomainReplication.enable = true). Complète
#               check_scale_replication_vms.sh, qui vérifie qu'une
#               réplication existe et est active, mais pas qu'elle est à jour.
#               Dernier snapshot répliqué = progress.snapshotTo quand le
#               transfert est complet (percentComplete = 100), sinon
#               progress.snapshotFrom (snapshotTo en cours d'envoi).
#               progress.valid = 0 : progression non fiable selon le schéma,
#               la réplication est signalée comme non vérifiable.
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_scale_replication_retard.sh -H <ip_cluster> [-w <heures>]
#                   [-c <heures>] [-x <vm1,vm2>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (24 h / 48 h) :
#   ./check_scale_replication_retard.sh -H 10.172.120.69
#
#   RPO de 4 h, CRITICAL au-delà de 12 h :
#   ./check_scale_replication_retard.sh -H 10.172.120.69 -w 4 -c 12
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_scale_replication_retard.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_scale_replication_retard]=/usr/lib/nagios/plugins/check_scale_replication_retard.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_scale_replication_retard -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_scale_replication_retard : /usr/lib/nagios/plugins/check_scale_replication_retard.sh -H $ARG1$
#   Commande Centreon :
#   check_scale_replication_retard!$HOSTADDRESS$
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
    echo "Usage : $(basename "$0") -H <ip_cluster> [-w <heures>] [-c <heures>] [-x <vm1,vm2>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du cluster Scale Computing source (obligatoire)"
    echo "  -w  Retard de réplication déclenchant le WARNING, en heures (défaut: 24)"
    echo "  -c  Retard de réplication déclenchant le CRITICAL, en heures (défaut: 48)"
    echo "  -x  VMs exclues, noms exacts séparés par des virgules (défaut: aucune)"
    echo "  -t  Timeout des appels API REST en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -H 10.172.120.69"
    echo "  $(basename "$0") -H 10.172.120.69 -w 4 -c 12"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_SCALE et MOT_DE_PASSE_SCALE"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Toutes les réplications actives sont à jour, ou aucune réplication active"
    echo "  1 = WARNING  Retard au-delà de -w, ou aucun snapshot répliqué connu"
    echo "  2 = CRITICAL Retard au-delà de -c"
    echo "  3 = UNKNOWN  API injoignable, progression non fiable (valid=0) sans autre défaut, ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
ip_cluster=""
timeout_api=10
seuil_warning=24
seuil_critique=48
vms_exclues=""

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:w:c:x:t:h" opt; do
    case $opt in
        H) ip_cluster="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
        x) vms_exclues="$OPTARG" ;;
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
appeler_api "$ip_cluster" "VirDomain" json_vms
appeler_api "$ip_cluster" "VirDomainReplication" json_repl

# ── Analyse des réplications actives ───────────────────────────────────────
# Une ligne par réplication active : nom de la VM<US>libellé<US>timestamp du
# dernier snapshot répliqué ("" si aucun)<US>valid (0/1).
# Les timestamps au-delà de 10^11 sont des millisecondes (Condition en
# utilise) : ramenés en secondes par précaution.
resultat=$(echo "$json_repl" | jq -r --arg exclues "$vms_exclues" --slurpfile vms <(echo "$json_vms") '
    def secondes: if . == null then null elif . > 100000000000 then (. / 1000 | floor) else . end;
    ($exclues | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))) as $x |
    ($vms[0] | map({ (.uuid): .name }) | add // {}) as $nom_par_uuid |
    .[] | select(.enable == true) |
    ($nom_par_uuid[.sourceDomainUUID] // .sourceDomainUUID) as $nom |
    select(($nom | IN($x[])) | not) |
    (if (.progress.percentComplete // 0) >= 100 then .progress.snapshotTo.timestamp
     else .progress.snapshotFrom.timestamp end | secondes) as $ts |
    [ $nom, (.label // ""), ($ts // "" | tostring), (.progress.valid // 0 | tostring) ] | join("\u001f")
' 2>/dev/null)

if [[ $? -ne 0 ]]; then
    echo "UNKNOWN - Réponse API illisible sur ${ip_cluster}"
    exit $STATE_UNKNOWN
fi

if [[ -z "$resultat" ]]; then
    echo "OK - Aucune réplication active sur ${ip_cluster} | 'retard_max_h'=0;${seuil_warning};${seuil_critique};0"
    exit $STATE_OK
fi

maintenant=$(date +%s)
etat_final=$STATE_OK
nb_repl=0
nb_defaut=0
non_verifiables=""
retard_max=0
details=""
while IFS=$'\x1f' read -r nom libelle horodatage valide; do
    (( nb_repl++ ))
    etiquette="${nom}${libelle:+ (${libelle})}"
    if [[ "$valide" != "1" ]]; then
        non_verifiables+="${etiquette}, "
        continue
    fi
    if [[ -z "$horodatage" || "$horodatage" == "0" ]]; then
        (( nb_defaut++ ))
        (( etat_final < STATE_WARNING )) && etat_final=$STATE_WARNING
        details+="${etiquette} : aucun snapshot répliqué connu / "
        continue
    fi
    retard=$(( (maintenant - horodatage) / 3600 ))
    (( retard > retard_max )) && retard_max=$retard
    if (( retard >= seuil_critique )); then
        (( nb_defaut++ )); etat_final=$STATE_CRITICAL
        details+="${etiquette} : ${retard} h de retard / "
    elif (( retard >= seuil_warning )); then
        (( nb_defaut++ ))
        (( etat_final < STATE_WARNING )) && etat_final=$STATE_WARNING
        details+="${etiquette} : ${retard} h de retard / "
    fi
done <<< "$resultat"

perfdata="'retard_max_h'=${retard_max};${seuil_warning};${seuil_critique};0 'replications_en_retard'=${nb_defaut};;;0;${nb_repl}"
[[ -n "$non_verifiables" ]] && details+="progression non fiable (valid=0) : ${non_verifiables%, } / "

case $etat_final in
    2) echo "CRITICAL - ${nb_defaut} réplication(s) en retard sur ${nb_repl} : ${details% / } | ${perfdata}" ;;
    1) echo "WARNING - ${nb_defaut} réplication(s) en retard sur ${nb_repl} : ${details% / } | ${perfdata}" ;;
    *)
        if [[ -n "$non_verifiables" ]]; then
            echo "UNKNOWN - Retard de réplication non vérifiable : ${details% / } | ${perfdata}"
            exit $STATE_UNKNOWN
        fi
        echo "OK - ${nb_repl} réplication(s) à jour, retard max ${retard_max} h (seuils ${seuil_warning}/${seuil_critique} h) | ${perfdata}"
        ;;
esac
exit $etat_final
