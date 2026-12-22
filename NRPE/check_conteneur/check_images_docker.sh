#!/usr/bin/env bash
# =============================================================================
# NOM         : check_images_docker.sh
# DESCRIPTION : Vérifie l'âge des images Docker et l'espace disque total utilisé
# USAGE       : check_images_docker.sh [-w <jours_warn>] [-c <jours_crit>] [-C <gb_disk_crit>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut :
#   ./check_images_docker.sh
#
#   Avec seuils d'âge et d'espace personnalisés :
#   ./check_images_docker.sh -w 60 -c 120 -C 100
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_images_docker.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$ -C $_SERVICEDISKCRIT$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_images_docker]=/usr/lib/nagios/plugins/check_images_docker.sh -w $ARG1$ -c $ARG2$ -C $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_images_docker -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$ $_SERVICEDISKCRIT$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_images_docker : /usr/lib/nagios/plugins/check_images_docker.sh -w $ARG1$ -c $ARG2$ -C $ARG3$
#   Commande Centreon :
#   check_images_docker!$_SERVICEWARNING$$!$_SERVICECRITICAL$$!$_SERVICEDISKCRIT$$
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
WARN_JOURS=90
CRIT_JOURS=180
CRIT_GB=50

# Affichage de l'aide
usage() {
    echo "Usage: $(basename "$0") [-w <jours_warn>] [-c <jours_crit>] [-C <gb_disk_crit>] [-t <timeout>]"
    echo "  -w  Seuil warning pour l'âge des images en jours (défaut: ${WARN_JOURS})"
    echo "  -c  Seuil critical pour l'âge des images en jours (défaut: ${CRIT_JOURS})"
    echo "  -C  Seuil critical pour l'espace disque total en Go (défaut: ${CRIT_GB})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    exit "${UNKNOWN}"
}

# Lecture des options
while getopts "w:c:C:t:h" opt; do
    case "${opt}" in
        w) WARN_JOURS="${OPTARG}" ;;
        c) CRIT_JOURS="${OPTARG}" ;;
        C) CRIT_GB="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit "${UNKNOWN}" ;;
    esac
done

# Vérification que Docker est disponible
if ! command -v docker &>/dev/null; then
    echo "UNKNOWN - docker introuvable dans le PATH"
    exit "${UNKNOWN}"
fi

# Vérification que le daemon Docker est accessible
if ! timeout "${TIMEOUT}" docker info &>/dev/null 2>&1; then
    echo "CRITICAL - Le daemon Docker n'est pas accessible (service arrêté ou permissions insuffisantes)"
    exit "${CRITICAL}"
fi

# Récupération des images et de leurs dates de création
timestamp_maintenant=$(date +%s)
images_total=0
images_anciennes=0
messages_age=()

while IFS='|' read -r image_id created_at; do
    [[ -z "${image_id}" ]] && continue
    images_total=$(( images_total + 1 ))

    # Conversion de la date de création en timestamp
    ts_creation=$(date -d "${created_at}" +%s 2>/dev/null || echo "0")
    if [[ "${ts_creation}" -eq 0 ]]; then
        continue
    fi

    age_jours=$(( (timestamp_maintenant - ts_creation) / 86400 ))

    if [[ "${age_jours}" -ge "${CRIT_JOURS}" ]]; then
        images_anciennes=$(( images_anciennes + 1 ))
        messages_age+=("${image_id} (${age_jours}j)")
    elif [[ "${age_jours}" -ge "${WARN_JOURS}" ]]; then
        images_anciennes=$(( images_anciennes + 1 ))
        messages_age+=("${image_id} (${age_jours}j)")
    fi
done < <(timeout "${TIMEOUT}" docker images --format "{{.ID}}|{{.CreatedAt}}" 2>/dev/null || true)

# Calcul de l'espace disque total utilisé par Docker
espace_bytes=$(timeout "${TIMEOUT}" docker system df --format "{{.Size}}" 2>/dev/null | \
    awk '{
        total += $1
        if ($1 ~ /GB$/) { gsub(/GB$/, "", $1); total = total + $1 * 1073741824 }
        else if ($1 ~ /MB$/) { gsub(/MB$/, "", $1); total = total + $1 * 1048576 }
        else if ($1 ~ /kB$/) { gsub(/kB$/, "", $1); total = total + $1 * 1024 }
    } END { print int(total) }' || echo "0")

# Alternative plus fiable pour l'espace disque
espace_brut=$(timeout "${TIMEOUT}" docker system df 2>/dev/null | tail -1 | awk '{print $4}' || echo "0B")
espace_gb=0

if [[ "${espace_brut}" =~ ([0-9]+(\.[0-9]+)?)GB ]]; then
    espace_gb=$(echo "${BASH_REMATCH[1]}" | awk '{printf "%d", $1}')
elif [[ "${espace_brut}" =~ ([0-9]+(\.[0-9]+)?)MB ]]; then
    espace_gb=0
elif [[ "${espace_brut}" =~ ([0-9]+(\.[0-9]+)?)TB ]]; then
    espace_gb=$(echo "${BASH_REMATCH[1]}" | awk '{printf "%d", $1 * 1024}')
else
    # Calcul via la taille totale des images
    espace_gb=$(timeout "${TIMEOUT}" docker images --format "{{.Size}}" 2>/dev/null | \
        awk 'BEGIN{total=0}
             /GB/{gsub(/GB/,""); total += $1}
             /MB/{gsub(/MB/,""); total += $1/1024}
             /kB/{gsub(/kB/,""); total += $1/1048576}
             END{printf "%d", total}' || echo "0")
fi

perfdata="'images_total'=${images_total} 'espace_gb'=${espace_gb};;${CRIT_GB} 'images_anciennes'=${images_anciennes}"

# Évaluation des seuils (critique en priorité)
statut_final="${OK}"
messages_finaux=()

# Vérification de l'espace disque
if [[ "${espace_gb}" -ge "${CRIT_GB}" ]]; then
    statut_final="${CRITICAL}"
    messages_finaux+=("espace disque Docker : ${espace_gb} Go (seuil : ${CRIT_GB} Go)")
fi

# Vérification des images trop anciennes
if [[ "${images_anciennes}" -gt 0 ]]; then
    liste_anciennes=$(printf '%s, ' "${messages_age[@]}" | sed 's/, $//')
    messages_finaux+=("${images_anciennes} image(s) ancienne(s) : ${liste_anciennes}")

    # Détermination du niveau d'alerte pour l'âge
    while IFS='|' read -r image_id created_at; do
        [[ -z "${image_id}" ]] && continue
        ts_creation=$(date -d "${created_at}" +%s 2>/dev/null || echo "0")
        [[ "${ts_creation}" -eq 0 ]] && continue
        age_jours=$(( (timestamp_maintenant - ts_creation) / 86400 ))
        if [[ "${age_jours}" -ge "${CRIT_JOURS}" ]] && [[ "${statut_final}" -lt "${CRITICAL}" ]]; then
            statut_final="${CRITICAL}"
            break
        elif [[ "${age_jours}" -ge "${WARN_JOURS}" ]] && [[ "${statut_final}" -lt "${WARNING}" ]]; then
            statut_final="${WARNING}"
        fi
    done < <(timeout "${TIMEOUT}" docker images --format "{{.ID}}|{{.CreatedAt}}" 2>/dev/null || true)
fi

# Formatage du message final
if [[ "${#messages_finaux[@]}" -eq 0 ]]; then
    niveau="OK"
    message="OK - Docker : ${images_total} image(s), ${espace_gb} Go utilisés, aucune image ancienne"
else
    case "${statut_final}" in
        "${CRITICAL}") niveau="CRITICAL" ;;
        "${WARNING}")  niveau="WARNING"  ;;
        *)             niveau="OK"       ;;
    esac
    message="${niveau} - Docker : ${images_total} image(s) — $(printf '%s / ' "${messages_finaux[@]}" | sed 's, / $,,')"
fi

echo "${message} | ${perfdata}"
exit "${statut_final}"
