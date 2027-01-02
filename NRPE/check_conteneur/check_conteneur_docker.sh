#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_conteneur_docker.sh
# Description : Vérifie l'état d'exécution d'une liste de conteneurs Docker ; avec -a, un conteneur
#               arrêté volontairement (docker stop) est considéré comme normal
# Version     : 2.3
# Usage       : ./check_conteneur_docker.sh -n <cont1,cont2,...> [-a]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérifier plusieurs conteneurs :
#   ./check_conteneur_docker.sh -n nginx,redis,postgres
#
#   Conteneurs éteints hors usage (seul un arrêt non voulu alerte) :
#   ./check_conteneur_docker.sh -n server,watchtower -a
#
#   Vérifier un conteneur unique :
#   ./check_conteneur_docker.sh -n mon_app
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_conteneur_docker.sh -n $_SERVICECONTAINERS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_conteneur_docker]=/usr/lib/nagios/plugins/check_conteneur_docker.sh -n $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_conteneur_docker -a $_SERVICECONTAINERS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_conteneur_docker : /usr/lib/nagios/plugins/check_conteneur_docker.sh -n $ARG1$
#   Commande Centreon :
#   check_conteneur_docker!$_SERVICECONTAINERS$
#
# =============================================================================
# =============================================================================

# ── Fonctions ──────────────────────────────────────────────────────────────


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
afficher_aide() {
    echo "Usage : $(basename "$0") -n <conteneur1,conteneur2,...> [-a]"
    echo ""
    echo "  -n  Liste des conteneurs à vérifier, séparés par des virgules (obligatoire)"
    echo "  -a  Arrêt volontaire toléré : un conteneur arrêté par docker stop est considéré comme normal"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Exemple : $(basename "$0") -n nginx,redis,postgres"
    exit $OK
}

# Vrai (0) si le conteneur a été arrêté par un docker stop : avec une politique unless-stopped ou
# always, Docker relance de lui-même un conteneur qui plante, sauf s'il a été arrêté à la main
est_arret_volontaire() {
    local etat politique
    etat=$(timeout 15 docker inspect --format '{{.State.Status}}' "$1" 2>/dev/null)
    politique=$(timeout 15 docker inspect --format '{{.HostConfig.RestartPolicy.Name}}' "$1" 2>/dev/null)
    [[ "$etat" == "exited" && ( "$politique" == "unless-stopped" || "$politique" == "always" ) ]]
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
noms_conteneurs=""
arret_tolere=0

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "n:ah" opt; do
    case $opt in
        n) noms_conteneurs="$OPTARG" ;;
        a) arret_tolere=1 ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${noms_conteneurs:-}" ]] && { echo "UNKNOWN - Liste de conteneurs manquante (-n)"; exit $UNKNOWN; }

# ── Accès au démon Docker ──────────────────────────────────────────────────
# Démon arrêté ou droits manquants : on ne sait rien des conteneurs, les dire arrêtés serait faux
if ! erreur=$(timeout 15 docker ps -q 2>&1 >/dev/null); then
    erreur=$(head -n 1 <<< "$erreur" | tr '|' '/' | cut -c1-150)
    echo "UNKNOWN - Docker ne répond pas : ${erreur:-aucune réponse en 15 s}"
    exit $UNKNOWN
fi

# ── Construction du tableau de conteneurs ─────────────────────────────────
IFS=',' read -ra CONTENEURS <<< "$noms_conteneurs"

NB_CONTENEURS_ACTIFS=0
CONTENEURS_MANQUANTS=()
CONTENEURS_ARRETES=()

for conteneur in "${CONTENEURS[@]}"; do
    conteneur="${conteneur// /}"
    if timeout 15 docker ps --format '{{.Names}}' | grep -q "^${conteneur}$"; then
        (( NB_CONTENEURS_ACTIFS++ ))
    elif [[ $arret_tolere -eq 1 ]] && est_arret_volontaire "$conteneur"; then
        CONTENEURS_ARRETES+=("$conteneur")
    else
        CONTENEURS_MANQUANTS+=("$conteneur")
    fi
done

MANQUANTS_STR=$(printf '%s, ' "${CONTENEURS_MANQUANTS[@]}" | sed 's/, $//')
ARRETES_STR=$(printf '%s, ' "${CONTENEURS_ARRETES[@]}" | sed 's/, $//')
TOTAL=${#CONTENEURS[@]}

if [[ ${#CONTENEURS_ARRETES[@]} -gt 0 && ${#CONTENEURS_MANQUANTS[@]} -eq 0 ]]; then
    echo "OK - ${NB_CONTENEURS_ACTIFS}/${TOTAL} conteneur(s) en cours d'exécution, arrêt volontaire : $ARRETES_STR | 'statut'=0;1;2;0;2"
    exit $OK
elif [[ $NB_CONTENEURS_ACTIFS -eq $TOTAL ]]; then
    echo "OK - Tous les conteneurs sont en cours d'exécution. | 'statut'=0;1;2;0;2"
    exit $OK
elif [[ $((NB_CONTENEURS_ACTIFS + ${#CONTENEURS_ARRETES[@]})) -gt 0 ]]; then
    echo "WARNING - Seulement $NB_CONTENEURS_ACTIFS/${TOTAL} conteneur(s) en cours d'exécution. Manquant(s) : $MANQUANTS_STR${ARRETES_STR:+ (arrêt volontaire : $ARRETES_STR)} | 'statut'=1;1;2;0;2"
    exit $WARNING
else
    echo "CRITICAL - Aucun des conteneurs n'est en cours d'exécution ! Manquant(s) : $MANQUANTS_STR | 'statut'=2;1;2;0;2"
    exit $CRITICAL
fi
