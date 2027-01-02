#!/usr/bin/env bash
# =============================================================================
# NOM         : check_raid.sh
# DESCRIPTION : Vérifie l'état des contrôleurs RAID (mdadm, MegaRAID, HP SmartArray)
#               et, pour mdadm, donne le numéro de série du disque à remplacer
# USAGE       : check_raid.sh [-d <device>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Détection automatique du RAID :
#   ./check_raid.sh
#
#   Vérification d'un device RAID spécifique :
#   ./check_raid.sh -d /dev/md0
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_raid.sh -d $_SERVICERAIDDEV$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Prérequis : sudo configuré via /etc/sudoers.d/monitoring-plugins-custom
#   (mdadm/storcli/ssacli nécessitent root pour lire les détails RAID)
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_raid]=/usr/lib/nagios/plugins/check_raid.sh -d $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_raid -a $_SERVICERAIDDEV$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Prérequis : sudo configuré via /etc/sudoers.d/monitoring-plugins-custom
#   (mdadm/storcli/ssacli nécessitent root pour lire les détails RAID)
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_raid : /usr/lib/nagios/plugins/check_raid.sh -d $ARG1$
#   Commande Centreon :
#   check_raid!$_SERVICERAIDDEV$
#
# =============================================================================
# =============================================================================

# Codes de retour Nagios
OK=0
WARNING=1
CRITICAL=2
UNKNOWN=3

# Valeurs par défaut
TIMEOUT=30
DEVICE="auto"

# Affiche l'aide
usage() {
    echo "Usage: $(basename "$0") [-d <device>] [-t <timeout>]"
    echo "  -d  Périphérique RAID à vérifier (ex: /dev/md0), 'auto' pour détection automatique"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Affiche cette aide"
    exit "${UNKNOWN}"
}

# Analyse des arguments
while getopts "d:t:h" opt; do
    case "${opt}" in
        d) DEVICE="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : ${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

# Compteurs globaux
arrays_ok=0
arrays_ko=0
disques_ok=0
disques_ko=0
messages_critiques=()
messages_warnings=()
messages_inconnus=()

# Exécute un outil RAID, puis le retente par sudo s'il ne rend rien
lire() {
    local sortie
    sortie=$(LC_ALL=C timeout "${TIMEOUT}" "$@" 2>/dev/null)
    [[ -z "${sortie}" && "${EUID}" -ne 0 ]] && sortie=$(LC_ALL=C timeout "${TIMEOUT}" sudo -n "$@" 2>/dev/null)
    echo "${sortie}"
}

# Numéro de série du disque physique qui porte un périphérique (disque ou partition).
# lsblk d'abord : il lit le cache d'udev, sans root et sans interroger un disque
# mourant, qui pourrait bloquer la sonde. smartctl ne sert qu'en second recours.
numero_serie() {
    local disque serie
    read -r disque _ serie < <(lsblk -nsro NAME,TYPE,SERIAL "/dev/$1" 2>/dev/null | awk '$2 == "disk"')
    if [[ -z "${serie}" ]]; then
        serie=$(TIMEOUT=5 lire smartctl -i "/dev/${disque:-$1}" | sed -nE 's/^Serial [Nn]umber: *//p')
    fi
    echo "${serie:-illisible}"
}

# Liste « vde (série ABC123) » des membres d'une grappe md dans l'état donné (faulty, in_sync)
membres_md() {
    local fichier membre liste=""
    for fichier in "/sys/block/$1/md"/dev-*/state; do
        grep -qw "$2" "${fichier}" 2>/dev/null || continue
        membre=$(basename "$(dirname "${fichier}")")
        membre="${membre#dev-}"
        membre="${membre//!//}"
        liste+="${liste:+, }${membre} (série $(numero_serie "${membre}"))"
    done
    echo "${liste}"
}

# ---------------------------------------------------------
# Vérification mdadm (Linux Software RAID)
# ---------------------------------------------------------
check_mdadm() {
    # Lire /proc/mdstat pour détecter les arrays
    local arrays=()
    if [[ "${DEVICE}" == "auto" ]]; then
        [[ -r /proc/mdstat ]] || return
        while IFS= read -r ligne; do
            [[ "${ligne}" =~ ^(md[^[:space:]]+)[[:space:]]*: ]] && arrays+=("/dev/${BASH_REMATCH[1]}")
        done < /proc/mdstat
    else
        arrays=("${DEVICE}")
    fi

    [[ ${#arrays[@]} -eq 0 ]] && return

    for array in "${arrays[@]}"; do
        # État par mdadm (root requis), sinon par sysfs, lisible par tous
        local detail statut actifs defaillants dossier degrade grappe en_panne restants
        grappe=$(basename "$(readlink -f "${array}")")
        detail=$(lire mdadm --detail "${array}")
        if [[ -n "${detail}" ]]; then
            statut=$(awk -F' : ' 'tolower($1) ~ /^ *state$/ {print $2; exit}' <<< "${detail}" | tr -d ' ')
            actifs=$(awk -F' : ' 'tolower($1) ~ /active devices/ {print $2; exit}' <<< "${detail}" | tr -d ' ')
            defaillants=$(awk -F' : ' 'tolower($1) ~ /failed devices/ {print $2; exit}' <<< "${detail}" | tr -d ' ')
        else
            dossier="/sys/block/${grappe}/md"
            if [[ ! -r "${dossier}/array_state" ]]; then
                messages_inconnus+=("${array} illisible (mdadm absent ou droits root manquants)")
                continue
            fi
            statut=$(< "${dossier}/array_state")
            degrade=$(cat "${dossier}/degraded" 2>/dev/null)
            [[ "${degrade:-0}" -gt 0 ]] && statut="${statut},degraded"
            actifs=$(cat "${dossier}"/dev-*/state 2>/dev/null | grep -c in_sync)
            defaillants=$(cat "${dossier}"/dev-*/state 2>/dev/null | grep -c faulty)
        fi

        disques_ok=$((disques_ok + ${actifs:-0}))
        disques_ko=$((disques_ko + ${defaillants:-0}))
        en_panne=$(membres_md "${grappe}" faulty)
        [[ "${defaillants:-0}" -gt 0 ]] && messages_critiques+=("${array} : ${defaillants} disque(s) défaillant(s)${en_panne:+ : ${en_panne}}")

        # L'état cumule des mots : « clean, degraded, recovering », « active, checking »
        case ",${statut}," in
            *,degraded,*)
                # Disque disparu ou muet : on donne ceux qui restent, à ne surtout pas retirer
                restants=""
                if [[ -z "${en_panne}" || "${en_panne}" == *illisible* ]]; then
                    restants=$(membres_md "${grappe}" in_sync)
                fi
                messages_critiques+=("Array ${array} est DÉGRADÉ (statut: ${statut})${restants:+, à garder : ${restants}}")
                arrays_ko=$((arrays_ko + 1))
                ;;
            *,FAILED,*|*,failed,*|*,inactive,*|*,broken,*|*,clear,*|*,Notstarted,*)
                messages_critiques+=("Array ${array} est EN PANNE (statut: ${statut})")
                arrays_ko=$((arrays_ko + 1))
                ;;
            *,clean,*|*,active,*|*,active-idle,*|*,write-pending,*|*,read-auto,*|*,readonly,*)
                arrays_ok=$((arrays_ok + 1))
                ;;
            *)
                messages_warnings+=("Array ${array} statut inconnu : ${statut}")
                arrays_ok=$((arrays_ok + 1))
                ;;
        esac
    done
}

# ---------------------------------------------------------
# Vérification MegaRAID (megacli / storcli)
# ---------------------------------------------------------
check_megaraid() {
    local outil=""

    # Détecter l'outil disponible
    if command -v storcli &>/dev/null; then
        outil="storcli"
    elif command -v storcli64 &>/dev/null; then
        outil="storcli64"
    elif command -v megacli &>/dev/null; then
        outil="megacli"
    elif command -v MegaCli64 &>/dev/null; then
        outil="MegaCli64"
    else
        return
    fi

    # storcli termine ses tableaux par une légende (« Dgrd=Degraded », « UBad=… ») :
    # seules les lignes de données, repérées par leur identifiant, sont comptées.
    # Volumes : « 0/0 RAID1 Optl … », disques : « 252:0 8 Onln … »
    local etats_vd etats_pd sortie
    if [[ "${outil}" == storcli* ]]; then
        sortie=$(lire "${outil}" /call/vall show)
        etats_vd=$(awk '$1 ~ /^[0-9]+\/[0-9]+$/ { print $3 }' <<< "${sortie}")
        etats_pd=$(lire "${outil}" /call/eall/sall show | awk '/^ *[0-9]*:[0-9]+ / { print $3 }')
    else
        sortie=$(lire "${outil}" -LDInfo -Lall -aAll -NoLog)
        etats_vd=$(sed -nE 's/^State *: *([A-Za-z ]*[A-Za-z]).*/\1/p' <<< "${sortie}")
        etats_pd=$(lire "${outil}" -PDList -aAll -NoLog | sed -nE 's/^Firmware state: *([^,]*).*/\1/p')
    fi

    if [[ -z "${etats_vd}" ]]; then
        messages_inconnus+=("MegaRAID : aucun volume lu par ${outil} (droits root manquants ?)")
        return
    fi

    local etat
    while IFS= read -r etat; do
        case "${etat}" in
            Optl|Optimal) arrays_ok=$((arrays_ok + 1)) ;;
            *) arrays_ko=$((arrays_ko + 1)); messages_critiques+=("MegaRAID : volume en état ${etat}") ;;
        esac
    done <<< "${etats_vd}"

    while IFS= read -r etat; do
        [[ -z "${etat}" ]] && continue
        case "${etat}" in
            Onln|GHS|DHS|UGood|JBOD|Online|Hotspare|JBOD*|"Unconfigured(good)") disques_ok=$((disques_ok + 1)) ;;
            *) disques_ko=$((disques_ko + 1)); messages_critiques+=("MegaRAID : disque en état ${etat}") ;;
        esac
    done <<< "${etats_pd}"
}

# ---------------------------------------------------------
# Vérification HP SmartArray (hpssacli / ssacli)
# ---------------------------------------------------------
check_hp_smartarray() {
    local outil=""

    # Détecter l'outil disponible
    if command -v ssacli &>/dev/null; then
        outil="ssacli"
    elif command -v hpssacli &>/dev/null; then
        outil="hpssacli"
    else
        return
    fi

    # Lister les contrôleurs
    local ctrl_list slots=()
    ctrl_list=$(lire "${outil}" ctrl all show)
    while IFS= read -r ligne; do
        [[ "${ligne}" =~ Slot[[:space:]]+([0-9]+) ]] && slots+=("${BASH_REMATCH[1]}")
    done <<< "${ctrl_list}"

    if [[ ${#slots[@]} -eq 0 ]]; then
        messages_inconnus+=("HP SmartArray : aucun contrôleur lu par ${outil} (droits root manquants ?)")
        return
    fi

    # Seules les lignes « logicaldrive … » et « physicaldrive … » décrivent un objet ;
    # l'état y est un champ entier : « (136.7 GB, RAID 1, OK) », « (…, OK, active spare) »
    local slot ligne objets
    for slot in "${slots[@]}"; do
        objets=$(lire "${outil}" "ctrl" "slot=${slot}" ld all show; lire "${outil}" "ctrl" "slot=${slot}" pd all show)
        while IFS= read -r ligne; do
            case "${ligne}" in
                logicaldrive*", OK)"*|logicaldrive*", OK,"*) arrays_ok=$((arrays_ok + 1)) ;;
                logicaldrive*)
                    arrays_ko=$((arrays_ko + 1))
                    messages_critiques+=("HP SmartArray slot ${slot} : ${ligne}") ;;
                physicaldrive*", OK)"*|physicaldrive*", OK,"*) disques_ok=$((disques_ok + 1)) ;;
                physicaldrive*)
                    disques_ko=$((disques_ko + 1))
                    messages_critiques+=("HP SmartArray slot ${slot} : ${ligne}") ;;
            esac
        done < <(sed 's/^[[:space:]]*//' <<< "${objets}")
    done
}

# ---------------------------------------------------------
# Exécution des vérifications
# ---------------------------------------------------------
check_mdadm
check_megaraid
check_hp_smartarray

# Un RAID présent mais illisible n'est pas un RAID absent
if [[ ${arrays_ko} -eq 0 && ${disques_ko} -eq 0 && ${#messages_inconnus[@]} -gt 0 ]]; then
    echo "UNKNOWN - $(printf '%s, ' "${messages_inconnus[@]}" | sed 's/, $//')"
    exit "${UNKNOWN}"
fi

# Aucun contrôleur RAID détecté
if [[ ${arrays_ok} -eq 0 && ${arrays_ko} -eq 0 ]]; then
    echo "OK - Aucun contrôleur RAID détecté sur ce système | disques_ok=0 disques_ko=0 arrays_ok=0 arrays_ko=0"
    exit "${OK}"
fi

# Construction du message de sortie
perfdata="disques_ok=${disques_ok} disques_ko=${disques_ko} arrays_ok=${arrays_ok} arrays_ko=${arrays_ko}"

if [[ ${arrays_ko} -gt 0 ]] || [[ ${disques_ko} -gt 0 ]]; then
    message_details=$(printf '%s, ' "${messages_critiques[@]}" | sed 's/, $//')
    echo "CRITICAL - RAID dégradé : ${message_details} | ${perfdata}"
    exit "${CRITICAL}"
elif [[ ${#messages_warnings[@]} -gt 0 ]]; then
    message_details=$(printf '%s, ' "${messages_warnings[@]}" | sed 's/, $//')
    echo "WARNING - ${message_details} | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - Tous les arrays RAID sont opérationnels (${arrays_ok} array(s), ${disques_ok} disque(s)) | ${perfdata}"
    exit "${OK}"
fi
