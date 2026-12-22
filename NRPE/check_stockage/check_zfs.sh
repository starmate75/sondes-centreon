#!/usr/bin/env bash
# =============================================================================
# NOM         : check_zfs.sh
# DESCRIPTION : Vérifie l'état des pools ZFS (statut, scrub, espace, erreurs)
# USAGE       : check_zfs.sh [-p <pool>] [-w <usage_pct>] [-c <usage_pct>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de tous les pools ZFS :
#   ./check_zfs.sh
#
#   Vérification d'un pool spécifique :
#   ./check_zfs.sh -p rpool -w 75 -c 85
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_zfs.sh -p $_SERVICEZFSPOOL$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_zfs]=/usr/lib/nagios/plugins/check_zfs.sh -p $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_zfs -a $_SERVICEZFSPOOL$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_zfs : /usr/lib/nagios/plugins/check_zfs.sh -p $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_zfs!$_SERVICEZFSPOOL$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# Codes de retour Nagios
OK=0
WARNING=1
CRITICAL=2
UNKNOWN=3

# Valeurs par défaut
POOL=""
WARN_PCT=80
CRIT_PCT=90
TIMEOUT=30

# Affiche l'aide
usage() {
    echo "Usage: $(basename "$0") [-p <pool>] [-w <usage_pct>] [-c <usage_pct>] [-t <timeout>]"
    echo "  -p  Nom du pool ZFS à vérifier (défaut: tous)"
    echo "  -w  Seuil WARNING usage % (défaut: ${WARN_PCT})"
    echo "  -c  Seuil CRITICAL usage % (défaut: ${CRIT_PCT})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Affiche cette aide"
    exit "${UNKNOWN}"
}

# Analyse des arguments
while getopts "p:w:c:t:h" opt; do
    case "${opt}" in
        p) POOL="${OPTARG}" ;;
        w) WARN_PCT="${OPTARG}" ;;
        c) CRIT_PCT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : ${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

# Vérifier si zpool est disponible
if ! command -v zpool &>/dev/null; then
    echo "UNKNOWN - Commande 'zpool' introuvable. ZFS est-il installé ?"
    exit "${UNKNOWN}"
fi

# Récupérer la liste des pools
if [[ -n "${POOL}" ]]; then
    pools_list=$(timeout "${TIMEOUT}" zpool list -H -o name "${POOL}" 2>/dev/null)
    if [[ -z "${pools_list}" ]]; then
        echo "UNKNOWN - Pool ZFS '${POOL}' introuvable"
        exit "${UNKNOWN}"
    fi
    pools=("${POOL}")
else
    if ! pools_list=$(timeout "${TIMEOUT}" zpool list -H -o name 2>/dev/null); then
        echo "UNKNOWN - Échec de 'zpool list' (module ZFS non chargé ou droits insuffisants)"
        exit "${UNKNOWN}"
    fi
    pools=()
    [[ -n "${pools_list}" ]] && mapfile -t pools <<< "${pools_list}"
fi

if [[ ${#pools[@]} -eq 0 ]]; then
    echo "OK - Aucun pool ZFS présent sur ce système | usage_pct=0;${WARN_PCT};${CRIT_PCT} erreurs_read=0 erreurs_write=0"
    exit "${OK}"
fi

# Compteurs globaux
etat_global="${OK}"
messages=()
erreurs_read_total=0
erreurs_write_total=0
erreurs_cksum_total=0
usage_pct_max=0

for pool in "${pools[@]}"; do
    # Récupérer les stats du pool (capacité, health, erreurs)
    stats=$(timeout "${TIMEOUT}" zpool list -H -o name,capacity,health "${pool}" 2>/dev/null)
    # Les compteurs d'erreurs ne sont pas des propriétés de pool : ils ne figurent
    # que dans zpool status, par périphérique ; on retient le pire de chaque colonne
    detail_pool=$(LC_ALL=C timeout "${TIMEOUT}" zpool status -p "${pool}" 2>/dev/null)

    if [[ -z "${stats}" || -z "${detail_pool}" ]]; then
        messages+=("Impossible de lire le pool ${pool}")
        [[ "${etat_global}" != "${CRITICAL}" ]] && etat_global="${UNKNOWN}"
        continue
    fi

    pool_nom=$(echo "${stats}" | awk '{print $1}')
    pool_capa=$(echo "${stats}" | awk '{print $2}' | tr -d '%')
    pool_health=$(echo "${stats}" | awk '{print $3}')
    read -r pool_read pool_write pool_cksum < <(awk '
        /^[ \t]*NAME +STATE +READ +WRITE +CKSUM/ { dans = 1; next }
        /^errors:/ { dans = 0 }
        dans && $3 ~ /^[0-9]+$/ { if ($3 > r) r = $3; if ($4 > w) w = $4; if ($5 > c) c = $5 }
        END { print r + 0, w + 0, c + 0 }' <<< "${detail_pool}")

    erreurs_read_total=$((erreurs_read_total + pool_read))
    erreurs_write_total=$((erreurs_write_total + pool_write))
    erreurs_cksum_total=$((erreurs_cksum_total + pool_cksum))

    # Mémoriser l'usage maximal
    if [[ "${pool_capa}" =~ ^[0-9]+$ ]] && [[ ${pool_capa} -gt ${usage_pct_max} ]]; then
        usage_pct_max="${pool_capa}"
    fi

    # Évaluation du statut du pool
    case "${pool_health}" in
        ONLINE)
            # Vérifier les erreurs
            if [[ ${pool_read} -gt 0 ]] || [[ ${pool_write} -gt 0 ]] || [[ ${pool_cksum} -gt 0 ]]; then
                messages+=("ERREURS pool ${pool_nom} : read=${pool_read} write=${pool_write} cksum=${pool_cksum}")
                etat_global="${CRITICAL}"
            else
                # Vérifier l'espace
                if [[ "${pool_capa}" =~ ^[0-9]+$ ]]; then
                    if [[ ${pool_capa} -ge ${CRIT_PCT} ]]; then
                        messages+=("CRITIQUE espace pool ${pool_nom} : ${pool_capa}% utilisé")
                        etat_global="${CRITICAL}"
                    elif [[ ${pool_capa} -ge ${WARN_PCT} ]]; then
                        messages+=("WARNING espace pool ${pool_nom} : ${pool_capa}% utilisé")
                        if [[ "${etat_global}" == "${OK}" ]]; then
                            etat_global="${WARNING}"
                        fi
                    else
                        messages+=("OK pool ${pool_nom} : ${pool_health} ${pool_capa}% utilisé")
                    fi
                fi
            fi
            ;;
        DEGRADED)
            messages+=("DÉGRADÉ pool ${pool_nom} (${pool_capa}% utilisé)")
            etat_global="${CRITICAL}"
            ;;
        FAULTED|REMOVED|UNAVAIL)
            messages+=("EN PANNE pool ${pool_nom} : ${pool_health}")
            etat_global="${CRITICAL}"
            ;;
        *)
            messages+=("Statut inconnu pool ${pool_nom} : ${pool_health}")
            if [[ "${etat_global}" != "${CRITICAL}" ]]; then
                etat_global="${WARNING}"
            fi
            ;;
    esac

    # Vérifier la date du dernier scrub
    if grep -qE "scan: *none requested|no scrubs have been run" <<< "${detail_pool}"; then
        messages+=("Aucun scrub effectué sur ${pool_nom}")
    fi
done

# Construction du message de sortie
message_joint=$(printf '%s, ' "${messages[@]}" | sed 's/, $//')
perfdata="usage_pct=${usage_pct_max}%;${WARN_PCT};${CRIT_PCT} erreurs_read=${erreurs_read_total} erreurs_write=${erreurs_write_total}"

case "${etat_global}" in
    "${CRITICAL}")
        echo "CRITICAL - ZFS : ${message_joint} | ${perfdata}"
        exit "${CRITICAL}"
        ;;
    "${WARNING}")
        echo "WARNING - ZFS : ${message_joint} | ${perfdata}"
        exit "${WARNING}"
        ;;
    "${UNKNOWN}")
        echo "UNKNOWN - ZFS : ${message_joint} | ${perfdata}"
        exit "${UNKNOWN}"
        ;;
    *)
        echo "OK - ZFS opérationnel (${#pools[@]} pool(s)) : ${message_joint} | ${perfdata}"
        exit "${OK}"
        ;;
esac
