#!/usr/bin/env bash
# =============================================================================
# NOM         : check_swap_activite.sh
# DESCRIPTION : Vérifie l'activité du swap (pages échangées par seconde) et
#               identifie les processus swappés en cas d'alerte
# USAGE       : check_swap_activite.sh [-w <warn>] [-c <crit>] [-m <mode>] [-t <timeout>] [-p <top>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 2.1
# DATE        : 2026-10-28
# =============================================================================
# Compare les valeurs pswpin/pswpout de /proc/vmstat avec un cache pour
# calculer le nombre de pages swappées par seconde depuis le dernier check.
# Le déclencheur reste l'activité et non l'occupation : un processus dont la
# mémoire dort en swap depuis des semaines ne coûte rien, c'est le va-et-vient
# permanent qui dégrade la machine. En cas d'alerte, liste les processus
# occupant du swap (agrégés par nom) et l'occupation globale.
# Mode « entree » (-m) : seules les relectures depuis le swap comptent. Avec
# MGLRU (noyaux 6.x récents), un pic ponctuel (mise à jour du noyau, docker
# build) envoie en swap des pages froides jamais relues : écritures sans
# pénurie réelle, cas du serveur Centreon le 28/10/2026.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (warn=100, crit=500 pages/s) :
#   ./check_swap_activite.sh
#
#   Seuils personnalisés :
#   ./check_swap_activite.sh -w 50 -c 200
#
#   Alerte sur les seules relectures depuis le swap :
#   ./check_swap_activite.sh -w 100 -c 500 -m entree
#
#   Avec timeout réduit et top 20 processus :
#   ./check_swap_activite.sh -w 100 -c 500 -t 5 -p 20
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_swap_activite.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_swap_activite]=/usr/lib/nagios/plugins/check_swap_activite.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_swap_activite -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_swap_activite : /usr/lib/nagios/plugins/check_swap_activite.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_swap_activite!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

readonly CACHE_DIR="/var/cache/centreon"
readonly CACHE_FILE="${CACHE_DIR}/swap_activite.cache"

WARN=100
CRIT=500
TIMEOUT=10
TOP_N=10
MODE="tout"

usage() {
    echo "Usage: $(basename "$0") [-w <warn>] [-c <crit>] [-m <mode>] [-t <timeout>] [-p <top>]"
    echo "  -w  Seuil warning en pages/s   (défaut: ${WARN})"
    echo "  -c  Seuil critical en pages/s  (défaut: ${CRIT})"
    echo "  -m  tout : entrées et sorties ; entree : relectures seules (défaut: ${MODE})"
    echo "  -t  Timeout en secondes        (défaut: ${TIMEOUT})"
    echo "  -p  Nombre de processus listés (défaut: ${TOP_N})"
    exit "${UNKNOWN}"
}

while getopts "w:c:m:t:p:h" opt; do
    case "${opt}" in
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        m) MODE="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        p) TOP_N="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if [[ "${MODE}" != "tout" && "${MODE}" != "entree" ]]; then
    echo "UNKNOWN - Mode inconnu : ${MODE} (tout ou entree)"
    exit "${UNKNOWN}"
fi

if [[ ! -r /proc/vmstat ]]; then
    echo "UNKNOWN - Impossible de lire /proc/vmstat"
    exit "${UNKNOWN}"
fi

vmstat_raw=$(timeout "${TIMEOUT}" cat /proc/vmstat 2>/dev/null)
if [[ $? -ne 0 || -z "${vmstat_raw}" ]]; then
    echo "UNKNOWN - Échec de la lecture de /proc/vmstat"
    exit "${UNKNOWN}"
fi

pswpin_now=$(echo "${vmstat_raw}"  | awk '/^pswpin /  {print $2}')
pswpout_now=$(echo "${vmstat_raw}" | awk '/^pswpout / {print $2}')

if [[ -z "${pswpin_now}" || -z "${pswpout_now}" ]]; then
    echo "UNKNOWN - Compteurs pswpin/pswpout introuvables dans /proc/vmstat"
    exit "${UNKNOWN}"
fi

swap_total_kb=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
swap_libre_kb=$(awk '/^SwapFree:/  {print $2}' /proc/meminfo 2>/dev/null)
swap_total_mo=$(( ${swap_total_kb:-0} / 1024 ))
swap_utilise_mo=$(( (${swap_total_kb:-0} - ${swap_libre_kb:-0}) / 1024 ))
if [[ "${swap_total_kb:-0}" -gt 0 ]]; then
    swap_utilise_pct=$(( (swap_total_kb - swap_libre_kb) * 100 / swap_total_kb ))
else
    swap_utilise_pct=0
fi

timestamp_now=$(date +%s)

if [[ ! -d "${CACHE_DIR}" ]]; then
    mkdir -p "${CACHE_DIR}" 2>/dev/null || {
        echo "UNKNOWN - Impossible de créer ${CACHE_DIR}"
        echo "UNKNOWN - Exécuter : sudo mkdir -p ${CACHE_DIR} && sudo chown centreon:centreon ${CACHE_DIR}"
        exit "${UNKNOWN}"
    }
fi

if [[ ! -w "${CACHE_DIR}" ]]; then
    echo "UNKNOWN - Répertoire ${CACHE_DIR} non accessible en écriture pour l'utilisateur courant"
    echo "UNKNOWN - Exécuter : sudo chown $(whoami):$(whoami) ${CACHE_DIR}"
    exit "${UNKNOWN}"
fi

if [[ ! -f "${CACHE_FILE}" ]]; then
    echo "${timestamp_now} ${pswpin_now} ${pswpout_now}" > "${CACHE_FILE}"
    echo "OK - Initialisation du cache swap (prochaine exécution fournira les données) | 'swap_in'=0;${WARN};${CRIT} 'swap_out'=0;${WARN};${CRIT}"
    exit "${OK}"
fi

cache_content=$(cat "${CACHE_FILE}" 2>/dev/null)
timestamp_prev=$(echo "${cache_content}" | awk '{print $1}')
pswpin_prev=$(echo "${cache_content}"    | awk '{print $2}')
pswpout_prev=$(echo "${cache_content}"   | awk '{print $3}')

if [[ -z "${timestamp_prev}" || -z "${pswpin_prev}" || -z "${pswpout_prev}" ]]; then
    echo "${timestamp_now} ${pswpin_now} ${pswpout_now}" > "${CACHE_FILE}"
    echo "OK - Cache corrompu, réinitialisation (prochaine exécution fournira les données) | 'swap_in'=0;${WARN};${CRIT} 'swap_out'=0;${WARN};${CRIT}"
    exit "${OK}"
fi

echo "${timestamp_now} ${pswpin_now} ${pswpout_now}" > "${CACHE_FILE}"

delta_t=$(( timestamp_now - timestamp_prev ))
if [[ "${delta_t}" -le 0 ]]; then
    echo "OK - Intervalle trop court pour calculer le delta | 'swap_in'=0;${WARN};${CRIT} 'swap_out'=0;${WARN};${CRIT}"
    exit "${OK}"
fi

delta_in=$(( pswpin_now   - pswpin_prev  ))
delta_out=$(( pswpout_now - pswpout_prev ))

if [[ "${delta_in}"  -lt 0 ]]; then delta_in=0;  fi
if [[ "${delta_out}" -lt 0 ]]; then delta_out=0; fi

swap_in_ps=$(awk  -v d="${delta_in}"  -v t="${delta_t}" 'BEGIN { printf "%d", d/t }')
swap_out_ps=$(awk -v d="${delta_out}" -v t="${delta_t}" 'BEGIN { printf "%d", d/t }')

if [[ "${MODE}" == "entree" ]]; then
    activite="${swap_in_ps}"
    seuils_out=";"
else
    activite=$(( swap_in_ps > swap_out_ps ? swap_in_ps : swap_out_ps ))
    seuils_out="${WARN};${CRIT}"
fi

perfdata="'swap_in'=${swap_in_ps};${WARN};${CRIT} 'swap_out'=${swap_out_ps};${seuils_out} 'swap_utilise'=${swap_utilise_mo}MB;;;0;${swap_total_mo} 'swap_utilise_pct'=${swap_utilise_pct}%;;;0;100"
message="Swap in: ${swap_in_ps} pages/s, out: ${swap_out_ps} pages/s (intervalle: ${delta_t}s). Occupation: ${swap_utilise_mo}/${swap_total_mo} Mo (${swap_utilise_pct}%)"

# Processus occupant du swap, agrégés par nom : Name précède toujours VmSwap
# dans /proc/<pid>/status, un seul parcours suffit pour apparier les deux.
processus_swap() {
    awk '
        /^Name:/   { nom = substr($0, index($0, $2)) }
        /^VmSwap:/ { if ($2 > 0) swap[nom] += $2 }
        END {
            for (n in swap) printf "%d %s\n", swap[n] / 1024, n
        }' /proc/[0-9]*/status 2>/dev/null | awk '$1 > 0' | sort -rn
}

resume_top=""
detail_long=""

if [[ "${activite}" -ge "${WARN}" ]]; then
    liste_brute=$(processus_swap)
    if [[ -n "${liste_brute}" ]]; then
        nb_total=$(echo "${liste_brute}" | wc -l)
        resume_top=$(echo "${liste_brute}" | head -3 | awk '{ nom = $2; for (i = 3; i <= NF; i++) nom = nom " " $i; printf "%s%s=%sMo", (NR > 1 ? ", " : ""), nom, $1 }')
        detail_long="Processus en swap (${nb_total} au total, ${TOP_N} premiers) :"$'\n'"$(echo "${liste_brute}" | head -n "${TOP_N}" | awk '{ nom = $2; for (i = 3; i <= NF; i++) nom = nom " " $i; printf "  %8s Mo  %s\n", $1, nom }')"
    fi
fi

[[ -n "${resume_top}" ]] && message="${message}. Top swap: ${resume_top}"

if [[ "${activite}" -ge "${CRIT}" ]]; then
    echo "CRITICAL - ${message} | ${perfdata}"
    [[ -n "${detail_long}" ]] && echo "${detail_long}"
    exit "${CRITICAL}"
elif [[ "${activite}" -ge "${WARN}" ]]; then
    echo "WARNING - ${message} | ${perfdata}"
    [[ -n "${detail_long}" ]] && echo "${detail_long}"
    exit "${WARNING}"
else
    echo "OK - ${message} | ${perfdata}"
    exit "${OK}"
fi
