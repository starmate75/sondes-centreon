#!/usr/bin/env bash
# =============================================================================
# NOM         : check_disque_io.sh
# DESCRIPTION : Vérifie les I/O disque (IOPS et débit) via /proc/diskstats
# USAGE       : check_disque_io.sh -d <device> [-w <warn>] [-c <crit>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# Format /proc/diskstats (champs utilisés) :
#  col 1  : majeur   col 2  : mineur   col 3  : device
#  col 4  : reads completed   col 6  : sectors read
#  col 8  : writes completed  col 10 : sectors written
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification des I/O sur sda :
#   ./check_disque_io.sh -d sda
#
#   Avec seuils IOPS personnalisés :
#   ./check_disque_io.sh -d nvme0n1 -w 2000 -c 8000
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_disque_io.sh -d $_SERVICEDEVICE$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_disque_io]=/usr/lib/nagios/plugins/check_disque_io.sh -d $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_disque_io -a $_SERVICEDEVICE$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_disque_io : /usr/lib/nagios/plugins/check_disque_io.sh -d $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_disque_io!$_SERVICEDEVICE$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# --- Codes retour Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Taille d'un secteur en octets (standard Linux) ---
readonly SECTEUR_OCTETS=512

# --- Valeurs par défaut ---
WARN=1000
CRIT=5000
TIMEOUT=10
DEVICE=""

# --- Affichage de l'aide ---
usage() {
    echo "Usage: $(basename "$0") -d <device> [-w <warn_iops>] [-c <crit_iops>] [-t <timeout>]"
    echo "  -d  Device à surveiller (ex: sda, nvme0n1) - obligatoire"
    echo "  -w  Seuil warning en IOPS   (défaut: ${WARN})"
    echo "  -c  Seuil critical en IOPS  (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes     (défaut: ${TIMEOUT})"
    exit "${UNKNOWN}"
}

# --- Parsing des options ---
while getopts "d:w:c:t:h" opt; do
    case "${opt}" in
        d) DEVICE="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

# --- Vérification du paramètre device ---
if [[ -z "${DEVICE}" ]]; then
    echo "UNKNOWN - Option -d (device) obligatoire"
    exit "${UNKNOWN}"
fi

# --- Lecture de /proc/diskstats (nécessaire pour la résolution du device) ---
if [[ ! -r /proc/diskstats ]]; then
    echo "UNKNOWN - Impossible de lire /proc/diskstats"
    exit "${UNKNOWN}"
fi

diskstats_raw=$(timeout "${TIMEOUT}" cat /proc/diskstats 2>/dev/null)
if [[ $? -ne 0 || -z "${diskstats_raw}" ]]; then
    echo "UNKNOWN - Échec de la lecture de /proc/diskstats"
    exit "${UNKNOWN}"
fi

# --- Résolution automatique : point de montage → nom de device ---
# Si -d reçoit un point de montage (/home, /) au lieu d'un device (sda, nvme0n1)
if [[ "${DEVICE}" == /* ]]; then
    device_resolu=$(findmnt -n -o SOURCE --target "${DEVICE}" 2>/dev/null | sed 's|/dev/||')
    if [[ -z "${device_resolu}" ]]; then
        echo "UNKNOWN - Impossible de résoudre le point de montage '${DEVICE}' en device"
        exit "${UNKNOWN}"
    fi

    # Cas LVM/mapper : /dev/mapper/vg-lv → dm-X via /sys/block/dm-*/dm/name
    if [[ "${device_resolu}" == mapper/* ]]; then
        mapper_name="${device_resolu#mapper/}"
        dm_device=""
        for dm_dir in /sys/block/dm-*/dm/name; do
            [[ -f "${dm_dir}" ]] || continue
            dm_name=$(cat "${dm_dir}" 2>/dev/null)
            if [[ "${dm_name}" == "${mapper_name}" ]]; then
                dm_device=$(basename "$(dirname "$(dirname "${dm_dir}")")")
                break
            fi
        done
        if [[ -n "${dm_device}" ]]; then
            DEVICE="${dm_device}"
        else
            echo "UNKNOWN - Impossible de résoudre ${device_resolu} en dm-X"
            exit "${UNKNOWN}"
        fi
    else
        # Chercher d'abord la partition exacte, puis le device parent
        if echo "${diskstats_raw}" | awk '{print $3}' | grep -q "^${device_resolu}$"; then
            DEVICE="${device_resolu}"
        else
            # Supprimer le numéro de partition final (sda1->sda, nvme0n1p1->nvme0n1)
            device_parent=$(echo "${device_resolu}" | sed 's/p\?[0-9]*$//')
            DEVICE="${device_parent}"
        fi
    fi
fi

# --- Répertoire et fichier cache (après résolution du device) ---
readonly CACHE_DIR="/var/cache/centreon"
readonly CACHE_FILE="${CACHE_DIR}/diskio_${DEVICE}.cache"

# --- Extraction des stats du device demandé ---
device_line=$(echo "${diskstats_raw}" | awk -v dev="${DEVICE}" '$3 == dev {print}')
if [[ -z "${device_line}" ]]; then
    echo "UNKNOWN - Device '${DEVICE}' introuvable dans /proc/diskstats"
    exit "${UNKNOWN}"
fi

reads_now=$(echo "${device_line}"    | awk '{print $4}')
sectors_r_now=$(echo "${device_line}" | awk '{print $6}')
writes_now=$(echo "${device_line}"   | awk '{print $8}')
sectors_w_now=$(echo "${device_line}" | awk '{print $10}')

timestamp_now=$(date +%s)

# --- Vérification des droits sur le répertoire de cache ---
if [[ ! -d "${CACHE_DIR}" ]]; then
    mkdir -p "${CACHE_DIR}" 2>/dev/null || {
        echo "UNKNOWN - Impossible de créer ${CACHE_DIR}"
        echo "UNKNOWN - Exécuter : sudo mkdir -p ${CACHE_DIR} && sudo chown nagios:monitoring ${CACHE_DIR} && sudo chmod 770 ${CACHE_DIR}"
        exit "${UNKNOWN}"
    }
fi

if [[ ! -w "${CACHE_DIR}" ]]; then
    echo "UNKNOWN - Répertoire ${CACHE_DIR} non accessible en écriture pour l'utilisateur courant"
    echo "UNKNOWN - Exécuter : sudo chown nagios:monitoring ${CACHE_DIR} && sudo chmod 770 ${CACHE_DIR}"
    exit "${UNKNOWN}"
fi

# --- Lecture du cache précédent ---
if [[ ! -f "${CACHE_FILE}" ]]; then
    # Aucun cache : initialisation
    echo "${timestamp_now} ${reads_now} ${writes_now} ${sectors_r_now} ${sectors_w_now}" > "${CACHE_FILE}"
    echo "OK - Initialisation du cache pour ${DEVICE} (prochaine exécution fournira les données) | 'reads_iops'=0;${WARN};${CRIT} 'writes_iops'=0;${WARN};${CRIT} 'read_kbs'=0 'write_kbs'=0"
    exit "${OK}"
fi

cache_content=$(cat "${CACHE_FILE}" 2>/dev/null)
timestamp_prev=$(echo "${cache_content}" | awk '{print $1}')
reads_prev=$(echo "${cache_content}"     | awk '{print $2}')
writes_prev=$(echo "${cache_content}"    | awk '{print $3}')
sectors_r_prev=$(echo "${cache_content}" | awk '{print $4}')
sectors_w_prev=$(echo "${cache_content}" | awk '{print $5}')

if [[ -z "${timestamp_prev}" || -z "${reads_prev}" || -z "${writes_prev}" ]]; then
    # Cache corrompu : réinitialisation
    echo "${timestamp_now} ${reads_now} ${writes_now} ${sectors_r_now} ${sectors_w_now}" > "${CACHE_FILE}"
    echo "OK - Cache corrompu pour ${DEVICE}, réinitialisation | 'reads_iops'=0;${WARN};${CRIT} 'writes_iops'=0;${WARN};${CRIT} 'read_kbs'=0 'write_kbs'=0"
    exit "${OK}"
fi

# Mise à jour du cache avec les valeurs actuelles
echo "${timestamp_now} ${reads_now} ${writes_now} ${sectors_r_now} ${sectors_w_now}" > "${CACHE_FILE}"

# --- Calcul du delta temporel ---
delta_t=$(( timestamp_now - timestamp_prev ))
if [[ "${delta_t}" -le 0 ]]; then
    echo "OK - Intervalle trop court pour calculer le delta | 'reads_iops'=0;${WARN};${CRIT} 'writes_iops'=0;${WARN};${CRIT} 'read_kbs'=0 'write_kbs'=0"
    exit "${OK}"
fi

# --- Calcul des deltas ---
delta_reads=$(( reads_now - reads_prev ))
delta_writes=$(( writes_now - writes_prev ))
delta_sectors_r=$(( sectors_r_now - sectors_r_prev ))
delta_sectors_w=$(( sectors_w_now - sectors_w_prev ))

# Sécurisation contre les compteurs réinitialisés
if [[ "${delta_reads}" -lt 0 ]]; then delta_reads=0; fi
if [[ "${delta_writes}" -lt 0 ]]; then delta_writes=0; fi
if [[ "${delta_sectors_r}" -lt 0 ]]; then delta_sectors_r=0; fi
if [[ "${delta_sectors_w}" -lt 0 ]]; then delta_sectors_w=0; fi

# --- Calcul des taux ---
reads_iops=$(awk -v d="${delta_reads}"     -v t="${delta_t}" 'BEGIN { printf "%d", d/t }')
writes_iops=$(awk -v d="${delta_writes}"   -v t="${delta_t}" 'BEGIN { printf "%d", d/t }')
read_kbs=$(awk -v s="${delta_sectors_r}"   -v t="${delta_t}" -v b="${SECTEUR_OCTETS}" \
    'BEGIN { printf "%d", (s * b) / (t * 1024) }')
write_kbs=$(awk -v s="${delta_sectors_w}"  -v t="${delta_t}" -v b="${SECTEUR_OCTETS}" \
    'BEGIN { printf "%d", (s * b) / (t * 1024) }')

# --- Perfdata ---
perfdata="'reads_iops'=${reads_iops};${WARN};${CRIT} 'writes_iops'=${writes_iops};${WARN};${CRIT} 'read_kbs'=${read_kbs} 'write_kbs'=${write_kbs}"

# --- Évaluation du statut ---
message="${DEVICE}: ${reads_iops} read IOPS, ${writes_iops} write IOPS, ${read_kbs} kB/s lus, ${write_kbs} kB/s écrits (intervalle: ${delta_t}s)"

if [[ "${reads_iops}" -ge "${CRIT}" || "${writes_iops}" -ge "${CRIT}" ]]; then
    echo "CRITICAL - ${message} | ${perfdata}"
    exit "${CRITICAL}"
elif [[ "${reads_iops}" -ge "${WARN}" || "${writes_iops}" -ge "${WARN}" ]]; then
    echo "WARNING - ${message} | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - ${message} | ${perfdata}"
    exit "${OK}"
fi
