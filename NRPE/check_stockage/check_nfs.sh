#!/usr/bin/env bash
# =============================================================================
# NOM         : check_nfs.sh
# DESCRIPTION : Vérifie que les partages NFS sont montés, accessibles et mesure la latence
# USAGE       : check_nfs.sh [-m <mount_point>] [-w <latency_ms>] [-c <latency_ms>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de tous les partages NFS montés :
#   ./check_nfs.sh
#
#   Vérification d'un point de montage spécifique :
#   ./check_nfs.sh -m /mnt/nas -w 500 -c 2000
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_nfs.sh -m $_SERVICEMOUNTPOINT$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_nfs]=/usr/lib/nagios/plugins/check_nfs.sh -m $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_nfs -a $_SERVICEMOUNTPOINT$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_nfs : /usr/lib/nagios/plugins/check_nfs.sh -m $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_nfs!$_SERVICEMOUNTPOINT$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# Codes de retour Nagios
OK=0
WARNING=1
CRITICAL=2
UNKNOWN=3

# Valeurs par défaut
MOUNT_POINT=""
WARN_MS=500
CRIT_MS=2000
TIMEOUT=10

# Affiche l'aide
usage() {
    echo "Usage: $(basename "$0") [-m <mount_point>] [-w <latency_ms>] [-c <latency_ms>] [-t <timeout>]"
    echo "  -m  Point de montage NFS à vérifier (défaut: tous les mounts NFS)"
    echo "  -w  Seuil WARNING latence en ms (défaut: ${WARN_MS})"
    echo "  -c  Seuil CRITICAL latence en ms (défaut: ${CRIT_MS})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Affiche cette aide"
    exit "${UNKNOWN}"
}

# Analyse des arguments
while getopts "m:w:c:t:h" opt; do
    case "${opt}" in
        m) MOUNT_POINT="${OPTARG}" ;;
        w) WARN_MS="${OPTARG}" ;;
        c) CRIT_MS="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : ${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

# Mesure de la latence d'accès à un point de montage (en millisecondes)
mesurer_latence_ms() {
    local point="$1"
    local debut fin duree_ns

    # Utiliser bash $EPOCHREALTIME si disponible (bash 5+), sinon date +%s%N
    local format_ns=0
    if [[ -n "${BASH_VERSINFO[0]}" ]] && [[ "${BASH_VERSINFO[0]}" -ge 5 ]]; then
        debut=$(awk "BEGIN{printf \"%.6f\", ${EPOCHREALTIME}}" 2>/dev/null || date +%s%N)
        timeout "${TIMEOUT}" stat "${point}" &>/dev/null
        local code=$?
        fin=$(awk "BEGIN{printf \"%.6f\", ${EPOCHREALTIME}}" 2>/dev/null || date +%s%N)
    else
        format_ns=1
        debut=$(date +%s%N)
        timeout "${TIMEOUT}" stat "${point}" &>/dev/null
        local code=$?
        fin=$(date +%s%N)
    fi

    if [[ ${code} -ne 0 ]]; then
        echo "-1"
        return
    fi

    # Calculer la durée en ms via awk (gère flottants EPOCHREALTIME et entiers nanosec)
    local duree_ms
    if [[ "${format_ns}" -eq 1 ]]; then
        duree_ms=$(awk "BEGIN{printf \"%.2f\", (${fin} - ${debut}) / 1000000}" 2>/dev/null || echo "0")
    else
        duree_ms=$(awk "BEGIN{printf \"%.2f\", (${fin} - ${debut}) * 1000}" 2>/dev/null || echo "0")
    fi
    echo "${duree_ms}"
}

# Récupérer la liste des mounts NFS
if [[ -n "${MOUNT_POINT}" ]]; then
    # Vérifier que le point de montage spécifié est bien NFS
    if ! mount | grep -qE " ${MOUNT_POINT} .*nfs"; then
        echo "CRITICAL - Point de montage NFS absent ou non monté : ${MOUNT_POINT} | latency_ms=0;${WARN_MS};${CRIT_MS} mounts_ok=0 mounts_ko=1"
        exit "${CRITICAL}"
    fi
    mounts_nfs=("${MOUNT_POINT}")
else
    # Détecter tous les mounts NFS
    mapfile -t mounts_nfs < <(mount | grep -E '\bnfs[0-9]?\b|\bnfs4\b' | awk '{print $3}')
fi

# Aucun mount NFS trouvé
if [[ ${#mounts_nfs[@]} -eq 0 ]]; then
    echo "OK - Aucun partage NFS monté sur ce système | latency_ms=0;${WARN_MS};${CRIT_MS} mounts_ok=0 mounts_ko=0"
    exit "${OK}"
fi

# Variables de résultat
mounts_ok=0
mounts_ko=0
latence_max=0
etat_global="${OK}"
messages=()

for point in "${mounts_nfs[@]}"; do
    # Vérifier l'accessibilité et mesurer la latence
    latence=$(mesurer_latence_ms "${point}")

    if [[ "${latence}" == "-1" ]]; then
        messages+=("INACCESSIBLE : ${point}")
        ((mounts_ko++))
        etat_global="${CRITICAL}"
        continue
    fi

    ((mounts_ok++))

    # Comparer avec les seuils (comparaison entière)
    latence_int=$(echo "${latence}" | cut -d'.' -f1)

    if [[ ${latence_int} -ge ${CRIT_MS} ]]; then
        messages+=("CRITIQUE latence ${point} : ${latence}ms")
        etat_global="${CRITICAL}"
    elif [[ ${latence_int} -ge ${WARN_MS} ]]; then
        messages+=("LENTE ${point} : ${latence}ms")
        if [[ "${etat_global}" != "${CRITICAL}" ]]; then
            etat_global="${WARNING}"
        fi
    else
        messages+=("OK ${point} : ${latence}ms")
    fi

    # Mémoriser la latence maximale
    if (( latence_int > latence_max )); then
        latence_max="${latence_int}"
    fi
done

# Construction du message de sortie
message_joint=$(IFS=", "; echo "${messages[*]}")
perfdata="latency_ms=${latence_max};${WARN_MS};${CRIT_MS} mounts_ok=${mounts_ok} mounts_ko=${mounts_ko}"

case "${etat_global}" in
    "${CRITICAL}")
        echo "CRITICAL - NFS : ${message_joint} | ${perfdata}"
        exit "${CRITICAL}"
        ;;
    "${WARNING}")
        echo "WARNING - NFS latence élevée : ${message_joint} | ${perfdata}"
        exit "${WARNING}"
        ;;
    *)
        echo "OK - NFS opérationnel (${mounts_ok} mount(s)) : ${message_joint} | ${perfdata}"
        exit "${OK}"
        ;;
esac
