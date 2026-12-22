#!/usr/bin/env bash
# =============================================================================
# NOM         : check_processus_zombie.sh
# DESCRIPTION : Détecte les processus en état zombie via /proc/*/status
# USAGE       : check_processus_zombie.sh [-w <warn>] [-c <crit>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut :
#   ./check_processus_zombie.sh
#
#   Seuils plus stricts :
#   ./check_processus_zombie.sh -w 3 -c 8
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_processus_zombie.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_processus_zombie]=/usr/lib/nagios/plugins/check_processus_zombie.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_processus_zombie -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_processus_zombie : /usr/lib/nagios/plugins/check_processus_zombie.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_processus_zombie!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Valeurs par défaut
WARN=5
CRIT=10

# Affichage de l'aide
afficher_aide() {
    echo "Usage: $(basename "$0") [-w <warn>] [-c <crit>]"
    echo ""
    echo "Options :"
    echo "  -w <warn>  Seuil warning pour le nombre de zombies (défaut: 5)"
    echo "  -c <crit>  Seuil critical pour le nombre de zombies (défaut: 10)"
    echo "  -h         Afficher cette aide"
    echo ""
    echo "Exemple :"
    echo "  $(basename "$0") -w 3 -c 8"
}

# Parsing des options
while getopts "w:c:h" opt; do
    case $opt in
        w) WARN="$OPTARG" ;;
        c) CRIT="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide : -$OPTARG"; exit $UNKNOWN ;;
    esac
done

# Vérification de la cohérence des seuils
if [[ "${WARN}" -ge "${CRIT}" ]]; then
    echo "UNKNOWN - Le seuil warning (${WARN}) doit être inférieur au seuil critical (${CRIT})"
    exit $UNKNOWN
fi

# Vérification que /proc est accessible
if [[ ! -d /proc ]]; then
    echo "UNKNOWN - /proc non disponible sur ce système"
    exit $UNKNOWN
fi

# Recherche des processus zombies dans /proc/*/status
nb_zombies=0
noms_zombies=()

for fichier_status in /proc/*/status; do
    # Vérification que le fichier existe et est lisible
    [[ ! -f "${fichier_status}" ]] && continue

    # Lecture de l'état du processus
    etat=$(awk '/^State:/ {print $2; exit}' "${fichier_status}" 2>/dev/null) || true

    # Vérification si l'état est Z (zombie)
    if [[ "${etat}" == "Z" ]]; then
        nb_zombies=$(( nb_zombies + 1 ))

        # Extraction du PID depuis le chemin /proc/<PID>/status
        pid=$(echo "${fichier_status}" | grep -oE '/proc/[0-9]+/' | grep -oE '[0-9]+') || true

        # Extraction du nom du processus
        nom=$(awk '/^Name:/ {print $2; exit}' "${fichier_status}" 2>/dev/null) || true
        nom=${nom:-"inconnu"}

        # Extraction du PPID (PID du processus parent)
        ppid=$(awk '/^PPid:/ {print $2; exit}' "${fichier_status}" 2>/dev/null) || true
        ppid=${ppid:-"?"}

        # Ajout à la liste (jusqu'à 5 entrées)
        if [[ "${#noms_zombies[@]}" -lt 5 ]]; then
            noms_zombies+=("${nom}(pid=${pid},ppid=${ppid})")
        fi
    fi
done

# Construction des données de performance
perfdata="'zombies'=${nb_zombies};${WARN};${CRIT}"

# Construction du détail des zombies pour le message
if [[ "${nb_zombies}" -gt 0 ]]; then
    detail_zombies=$(printf '%s, ' "${noms_zombies[@]}" | sed 's/, $//')
    if [[ "${nb_zombies}" -gt 5 ]]; then
        detail_zombies="${detail_zombies} (+ $((nb_zombies - 5)) autre(s))"
    fi
    info_zombies=" [${detail_zombies}]"
else
    info_zombies=""
fi

# Évaluation du résultat
if [[ "${nb_zombies}" -ge "${CRIT}" ]]; then
    echo "CRITICAL - ${nb_zombies} processus zombie(s) détecté(s)${info_zombies} | ${perfdata}"
    exit $CRITICAL
elif [[ "${nb_zombies}" -ge "${WARN}" ]]; then
    echo "WARNING - ${nb_zombies} processus zombie(s) détecté(s)${info_zombies} | ${perfdata}"
    exit $WARNING
else
    if [[ "${nb_zombies}" -eq 0 ]]; then
        echo "OK - Aucun processus zombie détecté | ${perfdata}"
    else
        echo "OK - ${nb_zombies} processus zombie(s)${info_zombies} | ${perfdata}"
    fi
    exit $OK
fi
