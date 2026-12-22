#!/usr/bin/env bash
# =============================================================================
# NOM         : check_podman.sh
# DESCRIPTION : Vérifie l'état des conteneurs Podman (running/stopped/unhealthy, CPU%, Mem%)
# USAGE       : check_podman.sh [-n <nom_container>] [-w <cpu_warn>] [-c <cpu_crit>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de tous les conteneurs Podman :
#   ./check_podman.sh
#
#   Vérification d'un conteneur spécifique :
#   ./check_podman.sh -n mon_conteneur
#
#   Avec seuils CPU personnalisés :
#   ./check_podman.sh -n mon_conteneur -w 70 -c 90
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_podman.sh -n $_SERVICECONTAINER$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_podman]=/usr/lib/nagios/plugins/check_podman.sh -n $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_podman -a $_SERVICECONTAINER$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_podman : /usr/lib/nagios/plugins/check_podman.sh -n $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_podman!$_SERVICECONTAINER$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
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
WARN_CPU=80
CRIT_CPU=95
NOM_CONTAINER=""

# Affichage de l'aide
usage() {
    echo "Usage: $(basename "$0") [-n <nom_container>] [-w <cpu_warn>] [-c <cpu_crit>] [-t <timeout>]"
    echo "  -n  Nom du conteneur spécifique à surveiller (défaut: tous)"
    echo "  -w  Seuil warning pour le CPU% (défaut: ${WARN_CPU})"
    echo "  -c  Seuil critical pour le CPU% (défaut: ${CRIT_CPU})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    exit "${UNKNOWN}"
}

# Lecture des options
while getopts "n:w:c:t:h" opt; do
    case "${opt}" in
        n) NOM_CONTAINER="${OPTARG}" ;;
        w) WARN_CPU="${OPTARG}" ;;
        c) CRIT_CPU="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit "${UNKNOWN}" ;;
    esac
done

# Vérification que Podman est disponible
if ! command -v podman &>/dev/null; then
    echo "UNKNOWN - podman introuvable dans le PATH"
    exit "${UNKNOWN}"
fi

# Vérification que Podman est accessible
if ! timeout "${TIMEOUT}" podman info &>/dev/null 2>&1; then
    echo "CRITICAL - Le service Podman n'est pas accessible"
    exit "${CRITICAL}"
fi

# Surveillance d'un conteneur spécifique
if [[ -n "${NOM_CONTAINER}" ]]; then
    # Vérification de l'existence du conteneur
    statut_container=$(timeout "${TIMEOUT}" podman inspect --format "{{.State.Status}}" "${NOM_CONTAINER}" 2>/dev/null || true)

    if [[ -z "${statut_container}" ]]; then
        echo "CRITICAL - Le conteneur '${NOM_CONTAINER}' n'existe pas ou est inaccessible"
        exit "${CRITICAL}"
    fi

    if [[ "${statut_container}" != "running" ]]; then
        echo "CRITICAL - Le conteneur '${NOM_CONTAINER}' n'est pas en cours d'exécution (statut : ${statut_container})"
        exit "${CRITICAL}"
    fi

    # Récupération des stats CPU et mémoire
    stats=$(timeout "${TIMEOUT}" podman stats --no-stream --format "{{.CPUPerc}}|{{.MemPerc}}" "${NOM_CONTAINER}" 2>/dev/null || true)

    cpu_pct=$(echo "${stats}" | cut -d'|' -f1 | tr -d '%' | awk '{printf "%d", $1}' || echo "0")
    mem_pct=$(echo "${stats}" | cut -d'|' -f2 | tr -d '%' | awk '{printf "%d", $1}' || echo "0")

    perfdata="'running'=1 'stopped'=0 'cpu_pct'=${cpu_pct}%;${WARN_CPU};${CRIT_CPU} 'mem_pct'=${mem_pct}%"

    if [[ "${cpu_pct}" -ge "${CRIT_CPU}" ]]; then
        echo "CRITICAL - Conteneur '${NOM_CONTAINER}' : CPU ${cpu_pct}% (seuil : ${CRIT_CPU}%), mémoire ${mem_pct}% | ${perfdata}"
        exit "${CRITICAL}"
    elif [[ "${cpu_pct}" -ge "${WARN_CPU}" ]]; then
        echo "WARNING - Conteneur '${NOM_CONTAINER}' : CPU ${cpu_pct}% (seuil : ${WARN_CPU}%), mémoire ${mem_pct}% | ${perfdata}"
        exit "${WARNING}"
    else
        echo "OK - Conteneur '${NOM_CONTAINER}' en cours d'exécution : CPU ${cpu_pct}%, mémoire ${mem_pct}% | ${perfdata}"
        exit "${OK}"
    fi
fi

# Surveillance de tous les conteneurs
nb_running=0
nb_stopped=0
nb_unhealthy=0
cpu_total=0
mem_total=0
nb_stats=0
containers_problemes=()

if ! liste_conteneurs=$(timeout "${TIMEOUT}" podman ps -a --format "{{.Names}}|{{.Status}}" 2>/dev/null); then
    echo "UNKNOWN - Échec de 'podman ps' pour $(id -un) (stockage inaccessible ou délai de ${TIMEOUT}s dépassé)"
    exit "${UNKNOWN}"
fi

# Récupération de la liste complète des conteneurs
while IFS='|' read -r nom statut health; do
    [[ -z "${nom}" ]] && continue

    case "${statut}" in
        running)
            nb_running=$(( nb_running + 1 ))
            # Vérification de l'état de santé si disponible
            if [[ "${health}" == "unhealthy" ]]; then
                nb_unhealthy=$(( nb_unhealthy + 1 ))
                containers_problemes+=("${nom} [unhealthy]")
            fi
            ;;
        exited|stopped)
            nb_stopped=$(( nb_stopped + 1 ))
            ;;
        *)
            nb_stopped=$(( nb_stopped + 1 ))
            ;;
    esac
done < <(awk -F'|' 'NF {
        # Santé en fin de libellé : « Up 2 hours (unhealthy) »
        status = $2
        sante = (status ~ /\(unhealthy\)/) ? "unhealthy" : ""
        if (status ~ /^Up/) stat = "running"
        else if (status ~ /^Exited/) stat = "exited"
        else stat = "stopped"
        print $1 "|" stat "|" sante
    }' <<< "${liste_conteneurs}")

# Récupération des stats globales (CPU et mémoire)
if [[ "${nb_running}" -gt 0 ]]; then
    while IFS='|' read -r cpu mem; do
        [[ -z "${cpu}" ]] && continue
        cpu_val=$(echo "${cpu}" | tr -d '%' | awk '{printf "%d", $1}' || echo "0")
        mem_val=$(echo "${mem}" | tr -d '%' | awk '{printf "%d", $1}' || echo "0")
        cpu_total=$(( cpu_total + cpu_val ))
        mem_total=$(( mem_total + mem_val ))
        nb_stats=$(( nb_stats + 1 ))
    done < <(timeout "${TIMEOUT}" podman stats --no-stream --format "{{.CPUPerc}}|{{.MemPerc}}" 2>/dev/null || true)
fi

# Calcul des moyennes
cpu_moy=0
mem_moy=0
if [[ "${nb_stats}" -gt 0 ]]; then
    cpu_moy=$(( cpu_total / nb_stats ))
    mem_moy=$(( mem_total / nb_stats ))
fi

perfdata="'running'=${nb_running} 'stopped'=${nb_stopped} 'cpu_pct'=${cpu_moy}%;${WARN_CPU};${CRIT_CPU} 'mem_pct'=${mem_moy}%"

# Évaluation
statut_final="${OK}"
messages=()

if [[ "${nb_unhealthy}" -gt 0 ]]; then
    statut_final="${CRITICAL}"
    liste_problemes=$(printf '%s, ' "${containers_problemes[@]}" | sed 's/, $//')
    messages+=("${nb_unhealthy} conteneur(s) unhealthy : ${liste_problemes}")
fi

if [[ "${cpu_moy}" -ge "${CRIT_CPU}" ]]; then
    statut_final="${CRITICAL}"
    messages+=("CPU moyen ${cpu_moy}% (seuil : ${CRIT_CPU}%)")
elif [[ "${cpu_moy}" -ge "${WARN_CPU}" ]] && [[ "${statut_final}" -lt "${WARNING}" ]]; then
    statut_final="${WARNING}"
    messages+=("CPU moyen ${cpu_moy}% (seuil : ${WARN_CPU}%)")
fi

# Formatage du message
if [[ "${#messages[@]}" -eq 0 ]]; then
    echo "OK - Podman : ${nb_running} en cours, ${nb_stopped} arrêté(s), CPU moy. ${cpu_moy}%, mém. moy. ${mem_moy}% | ${perfdata}"
else
    case "${statut_final}" in
        "${CRITICAL}") niveau="CRITICAL" ;;
        "${WARNING}")  niveau="WARNING"  ;;
        *)             niveau="OK"       ;;
    esac
    echo "${niveau} - Podman : ${nb_running} en cours, ${nb_stopped} arrêté(s) — $(printf '%s / ' "${messages[@]}" | sed 's, / $,,') | ${perfdata}"
fi

exit "${statut_final}"
