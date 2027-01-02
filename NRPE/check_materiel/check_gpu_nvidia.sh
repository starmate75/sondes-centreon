#!/usr/bin/env bash
# =============================================================================
# NOM         : check_gpu_nvidia.sh
# DESCRIPTION : Surveille un GPU NVIDIA via nvidia-smi
# USAGE       : check_gpu_nvidia.sh [-i <gpu_index>] [-w <warn_temp>] [-c <crit_temp>]
#               [-W <warn_mem%>] [-C <crit_mem%>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.3
# MODIF       : 1.3 : nom du programme lu sans processus
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification du premier GPU (index 0) :
#   ./check_gpu_nvidia.sh
#
#   Vérification d'un GPU spécifique avec seuils personnalisés :
#   ./check_gpu_nvidia.sh -i 1 -w 75 -c 85 -W 75 -C 90
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_gpu_nvidia.sh -i $_SERVICEGPUINDEX$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_gpu_nvidia]=/usr/lib/nagios/plugins/check_gpu_nvidia.sh -i $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_gpu_nvidia -a $_SERVICEGPUINDEX$ $_SERVICEWARNING$ $_SERVICECRITICAL$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_gpu_nvidia : /usr/lib/nagios/plugins/check_gpu_nvidia.sh -i $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_gpu_nvidia!$_SERVICEGPUINDEX$!$_SERVICEWARNING$!$_SERVICECRITICAL$
#
# =============================================================================
# =============================================================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"
readonly VERSION="1.3"

# Valeurs par défaut
WARN_TEMP=80
CRIT_TEMP=90
WARN_MEM=80
CRIT_MEM=95
TIMEOUT=10
GPU_INDEX=0

usage() {
    echo "Usage: ${PROGNAME} [-i <gpu_index>] [-w <warn_temp°C>] [-c <crit_temp°C>]"
    echo "       [-W <warn_mem%>] [-C <crit_mem%>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -i  Index du GPU à surveiller (défaut: 0)"
    echo "  -w  Seuil WARNING température °C (défaut: ${WARN_TEMP})"
    echo "  -c  Seuil CRITICAL température °C (défaut: ${CRIT_TEMP})"
    echo "  -W  Seuil WARNING mémoire GPU % (défaut: ${WARN_MEM})"
    echo "  -C  Seuil CRITICAL mémoire GPU % (défaut: ${CRIT_MEM})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "i:w:c:W:C:t:h" opt; do
    case "${opt}" in
        i) GPU_INDEX="${OPTARG}" ;;
        w) WARN_TEMP="${OPTARG}" ;;
        c) CRIT_TEMP="${OPTARG}" ;;
        W) WARN_MEM="${OPTARG}" ;;
        C) CRIT_MEM="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if ! command -v nvidia-smi &>/dev/null; then
    echo "UNKNOWN - Commande 'nvidia-smi' introuvable (pilote NVIDIA requis)"
    exit $UNKNOWN
fi

# Collecte des données GPU
gpu_data=$(timeout "${TIMEOUT}" nvidia-smi \
    --query-gpu=utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw,name \
    --format=csv,noheader,nounits \
    --id="${GPU_INDEX}" 2>/dev/null) || {
    echo "CRITICAL - Impossible de lire les données du GPU ${GPU_INDEX} (nvidia-smi échoué)"
    exit $CRITICAL
}

if [[ -z "${gpu_data}" ]]; then
    echo "CRITICAL - GPU ${GPU_INDEX} introuvable ou nvidia-smi n'a retourné aucune donnée"
    exit $CRITICAL
fi

# Parsing des données CSV
gpu_util=$(echo "${gpu_data}" | cut -d',' -f1 | tr -d ' ')
mem_used=$(echo "${gpu_data}" | cut -d',' -f2 | tr -d ' ')
mem_total=$(echo "${gpu_data}" | cut -d',' -f3 | tr -d ' ')
temperature=$(echo "${gpu_data}" | cut -d',' -f4 | tr -d ' ')
power_draw=$(echo "${gpu_data}" | cut -d',' -f5 | tr -d ' ')
gpu_name=$(echo "${gpu_data}" | cut -d',' -f6 | sed 's/^ //')

# Les pilotes récents renvoient des décimales (« 55.78 »), que (( )) refuse : la
# comparaison échouait et la sonde restait OK quelle que soit la température
temperature="${temperature%%.*}"
mem_used="${mem_used%%.*}"
mem_total="${mem_total%%.*}"
if [[ ! "${temperature}" =~ ^[0-9]+$ ]]; then
    echo "UNKNOWN - GPU ${GPU_INDEX} (${gpu_name}) : température illisible (« ${temperature} »)"
    exit $UNKNOWN
fi

# Calcul du pourcentage mémoire
[[ "${gpu_util}" =~ ^[0-9]+$ ]] || gpu_util="?"
mem_pct=0
if [[ "${mem_total}" =~ ^[0-9]+$ ]] && [[ "${mem_used}" =~ ^[0-9]+$ ]] && (( mem_total > 0 )); then
    mem_pct=$(( mem_used * 100 / mem_total ))
else
    echo "UNKNOWN - GPU ${GPU_INDEX} (${gpu_name}) : occupation mémoire illisible"
    exit $UNKNOWN
fi

# Gestion du power draw (peut être "N/A")
power_w=0
if [[ "${power_draw}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    power_w=$(echo "${power_draw}" | awk '{printf "%d", $1}')
fi

perfdata=""
[[ "${gpu_util}" =~ ^[0-9]+$ ]] && perfdata="'gpu_util_pct'=${gpu_util}%;;;0;100 "
perfdata+="'mem_pct'=${mem_pct}%;${WARN_MEM};${CRIT_MEM};0;100 'temperature'=${temperature};${WARN_TEMP};${CRIT_TEMP};0;100 'power_w'=${power_w}"

# Évaluation des seuils (température prioritaire)
if (( temperature >= CRIT_TEMP )); then
    echo "CRITICAL - GPU ${GPU_INDEX} (${gpu_name}) : température critique ${temperature}°C, util: ${gpu_util}%, mém: ${mem_pct}% (${mem_used}/${mem_total}MiB), puissance: ${power_w}W | ${perfdata}"
    exit $CRITICAL
fi

if (( mem_pct >= CRIT_MEM )); then
    echo "CRITICAL - GPU ${GPU_INDEX} (${gpu_name}) : mémoire critique ${mem_pct}% (${mem_used}/${mem_total}MiB), temp: ${temperature}°C | ${perfdata}"
    exit $CRITICAL
fi

if (( temperature >= WARN_TEMP )); then
    echo "WARNING - GPU ${GPU_INDEX} (${gpu_name}) : température élevée ${temperature}°C, util: ${gpu_util}%, mém: ${mem_pct}% | ${perfdata}"
    exit $WARNING
fi

if (( mem_pct >= WARN_MEM )); then
    echo "WARNING - GPU ${GPU_INDEX} (${gpu_name}) : mémoire élevée ${mem_pct}% (${mem_used}/${mem_total}MiB), temp: ${temperature}°C | ${perfdata}"
    exit $WARNING
fi

echo "OK - GPU ${GPU_INDEX} (${gpu_name}) : util ${gpu_util}%, mém ${mem_pct}% (${mem_used}/${mem_total}MiB), temp ${temperature}°C, ${power_w}W | ${perfdata}"
exit $OK
