#!/usr/bin/env bash
# =============================================================================
# NOM         : check_raid.sh
# DESCRIPTION : Vérifie l'état des contrôleurs RAID (mdadm, MegaRAID, HP SmartArray)
# USAGE       : check_raid.sh [-d <device>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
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
#   $USER1$/check_raid.sh -d $_SERVICERAIDDEV$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Prérequis : sudo configuré via /etc/sudoers.d/monitoring-plugins-custom
#   (mdadm/storcli/ssacli nécessitent root pour lire les détails RAID)
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_raid]=/usr/lib/nagios/plugins/check_raid.sh -d $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_raid -a $_SERVICERAIDDEV$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Prérequis : sudo configuré via /etc/sudoers.d/monitoring-plugins-custom
#   (mdadm/storcli/ssacli nécessitent root pour lire les détails RAID)
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_raid : /usr/lib/nagios/plugins/check_raid.sh -d $ARG1$
#   Commande Centreon :
#   check_raid!$_SERVICERAIDDEV$$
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

# ---------------------------------------------------------
# Vérification mdadm (Linux Software RAID)
# ---------------------------------------------------------
check_mdadm() {
    # Vérifier si mdadm est disponible
    if ! command -v mdadm &>/dev/null; then
        return
    fi

    # Vérifier si /proc/mdstat existe
    if [[ ! -f /proc/mdstat ]]; then
        return
    fi

    # Lire /proc/mdstat pour détecter les arrays
    local arrays=()
    if [[ "${DEVICE}" == "auto" ]]; then
        # Détection automatique via /proc/mdstat
        while IFS= read -r ligne; do
            if [[ "${ligne}" =~ ^(md[0-9]+) ]]; then
                arrays+=("/dev/${BASH_REMATCH[1]}")
            fi
        done < /proc/mdstat
    else
        arrays=("${DEVICE}")
    fi

    if [[ ${#arrays[@]} -eq 0 ]]; then
        return
    fi

    for array in "${arrays[@]}"; do
        # Récupérer le détail de l'array
        local detail
        detail=$(timeout "${TIMEOUT}" mdadm --detail "${array}" 2>/dev/null)
        if [[ $? -ne 0 ]]; then
            messages_critiques+=("Impossible de lire les détails de ${array}")
            ((arrays_ko++))
            continue
        fi

        # Extraire le statut
        local statut
        statut=$(awk -F': ' 'tolower($0) ~ /state :/ {print $2; exit}' <<< "${detail}" | tr -d ' ')

        # Compter les disques actifs/défaillants
        local actifs
        actifs=$(awk -F': ' 'tolower($0) ~ /active devices/ {print $2; exit}' <<< "${detail}" | tr -d ' ')
        local defaillants
        defaillants=$(awk -F': ' 'tolower($0) ~ /failed devices/ {print $2; exit}' <<< "${detail}" | tr -d ' ')

        disques_ok=$((disques_ok + ${actifs:-0}))
        disques_ko=$((disques_ko + ${defaillants:-0}))

        # Évaluer le statut
        case "${statut}" in
            clean|active)
                ((arrays_ok++))
                ;;
            degraded|clean,degraded|active,degraded)
                messages_critiques+=("Array ${array} est DÉGRADÉ (statut: ${statut})")
                ((arrays_ko++))
                ;;
            inactive|failed)
                messages_critiques+=("Array ${array} est EN PANNE (statut: ${statut})")
                ((arrays_ko++))
                ;;
            *)
                messages_warnings+=("Array ${array} statut inconnu : ${statut}")
                ((arrays_ok++))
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

    # Récupérer l'état des virtual drives
    local sortie_vd=""
    if [[ "${outil}" == "storcli" ]] || [[ "${outil}" == "storcli64" ]]; then
        sortie_vd=$(timeout "${TIMEOUT}" "${outil}" /call/vall show 2>/dev/null || true)
    else
        sortie_vd=$(timeout "${TIMEOUT}" "${outil}" -LDInfo -Lall -aAll -NoLog 2>/dev/null || true)
    fi

    if [[ -z "${sortie_vd}" ]]; then
        return
    fi

    # Analyser les états
    local nb_optimal
    nb_optimal=$(echo "${sortie_vd}" | grep -c -iE "Optl|Optimal" || true)
    local nb_degrade
    nb_degrade=$(echo "${sortie_vd}" | grep -c -iE "Dgrd|Degraded" || true)
    local nb_offline
    nb_offline=$(echo "${sortie_vd}" | grep -c -iE "Offln|Offline|Failed" || true)

    arrays_ok=$((arrays_ok + nb_optimal))
    arrays_ko=$((arrays_ko + nb_degrade + nb_offline))

    if [[ ${nb_degrade} -gt 0 ]]; then
        messages_critiques+=("MegaRAID : ${nb_degrade} volume(s) dégradé(s)")
    fi
    if [[ ${nb_offline} -gt 0 ]]; then
        messages_critiques+=("MegaRAID : ${nb_offline} volume(s) hors ligne")
    fi

    # Compter les disques physiques
    local sortie_pd=""
    if [[ "${outil}" == "storcli" ]] || [[ "${outil}" == "storcli64" ]]; then
        sortie_pd=$(timeout "${TIMEOUT}" "${outil}" /call/eall/sall show 2>/dev/null || true)
    else
        sortie_pd=$(timeout "${TIMEOUT}" "${outil}" -PDList -aAll -NoLog 2>/dev/null || true)
    fi

    if [[ -n "${sortie_pd}" ]]; then
        local pd_ok
        pd_ok=$(echo "${sortie_pd}" | grep -c -iE "Online|Onln|UBad|GHS" || true)
        local pd_ko
        pd_ko=$(echo "${sortie_pd}" | grep -c -iE "Failed|Flds|Msng" || true)
        disques_ok=$((disques_ok + pd_ok))
        disques_ko=$((disques_ko + pd_ko))
    fi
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
    local ctrl_list
    ctrl_list=$(timeout "${TIMEOUT}" "${outil}" ctrl all show 2>/dev/null || true)

    if [[ -z "${ctrl_list}" ]]; then
        return
    fi

    # Extraire les slots des contrôleurs
    local slots=()
    while IFS= read -r ligne; do
        if [[ "${ligne}" =~ Slot[[:space:]]+([0-9]+) ]]; then
            slots+=("${BASH_REMATCH[1]}")
        fi
    done <<< "${ctrl_list}"

    for slot in "${slots[@]}"; do
        # Vérifier les logical drives
        local ld_info
        ld_info=$(timeout "${TIMEOUT}" "${outil}" ctrl slot="${slot}" ld all show 2>/dev/null || true)

        if [[ -n "${ld_info}" ]]; then
            local nb_ok
            nb_ok=$(echo "${ld_info}" | grep -c -iE "OK|Ready" || true)
            local nb_ko
            nb_ko=$(echo "${ld_info}" | grep -c -iE "Failed|Recovering|Interim Recovery" || true)
            arrays_ok=$((arrays_ok + nb_ok))
            arrays_ko=$((arrays_ko + nb_ko))

            if [[ ${nb_ko} -gt 0 ]]; then
                messages_critiques+=("HP SmartArray slot ${slot} : ${nb_ko} volume(s) en erreur")
            fi
        fi

        # Vérifier les physical drives
        local pd_info
        pd_info=$(timeout "${TIMEOUT}" "${outil}" ctrl slot="${slot}" pd all show 2>/dev/null || true)

        if [[ -n "${pd_info}" ]]; then
            local pd_ok
            pd_ok=$(echo "${pd_info}" | grep -c -iE "OK" || true)
            local pd_ko
            pd_ko=$(echo "${pd_info}" | grep -c -iE "Failed|Predictive Failure" || true)
            disques_ok=$((disques_ok + pd_ok))
            disques_ko=$((disques_ko + pd_ko))

            if [[ ${pd_ko} -gt 0 ]]; then
                messages_critiques+=("HP SmartArray slot ${slot} : ${pd_ko} disque(s) physique(s) en erreur")
            fi
        fi
    done
}

# ---------------------------------------------------------
# Exécution des vérifications
# ---------------------------------------------------------
check_mdadm
check_megaraid
check_hp_smartarray

# Aucun contrôleur RAID détecté
if [[ ${arrays_ok} -eq 0 && ${arrays_ko} -eq 0 ]]; then
    echo "OK - Aucun contrôleur RAID détecté sur ce système | disques_ok=0 disques_ko=0 arrays_ok=0 arrays_ko=0"
    exit "${OK}"
fi

# Construction du message de sortie
perfdata="disques_ok=${disques_ok} disques_ko=${disques_ko} arrays_ok=${arrays_ok} arrays_ko=${arrays_ko}"

if [[ ${arrays_ko} -gt 0 ]] || [[ ${disques_ko} -gt 0 ]]; then
    message_details=$(IFS=", "; echo "${messages_critiques[*]}")
    echo "CRITICAL - RAID dégradé : ${message_details} | ${perfdata}"
    exit "${CRITICAL}"
elif [[ ${#messages_warnings[@]} -gt 0 ]]; then
    message_details=$(IFS=", "; echo "${messages_warnings[*]}")
    echo "WARNING - ${message_details} | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - Tous les arrays RAID sont opérationnels (${arrays_ok} array(s), ${disques_ok} disque(s)) | ${perfdata}"
    exit "${OK}"
fi
