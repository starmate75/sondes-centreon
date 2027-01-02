#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sante_docker.sh
# Description : Vérifie l'état de santé (healthcheck) d'une liste de conteneurs Docker ; avec -a, un
#               conteneur arrêté volontairement (docker stop) est considéré comme normal
# Version     : 2.3
# Usage       : ./check_sante_docker.sh -n <cont1,cont2,...> [-a]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérifier l'état de santé de plusieurs conteneurs :
#   ./check_sante_docker.sh -n nginx,redis,postgres
#
#   Conteneurs éteints hors usage (seul un arrêt non voulu alerte) :
#   ./check_sante_docker.sh -n server,watchtower -a
#
#   Vérifier un conteneur unique :
#   ./check_sante_docker.sh -n mon_app
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sante_docker.sh -n $_SERVICECONTAINERS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_sante_docker]=/usr/lib/nagios/plugins/check_sante_docker.sh -n $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_sante_docker -a $_SERVICECONTAINERS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_sante_docker : /usr/lib/nagios/plugins/check_sante_docker.sh -n $ARG1$
#   Commande Centreon :
#   check_sante_docker!$_SERVICECONTAINERS$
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

CONTENEURS_KO=()
CONTENEURS_OK=()
CONTENEURS_ARRETES=()

for conteneur in "${CONTENEURS[@]}"; do
    conteneur="${conteneur// /}"
    STATUS=$(timeout 15 docker inspect --format '{{.State.Status}}' "$conteneur" 2>/dev/null)
    if [[ -z "$STATUS" ]]; then
        CONTENEURS_KO+=("$conteneur (introuvable)")
        continue
    fi

    # Avec une politique unless-stopped ou always, Docker relance de lui-même un conteneur qui
    # plante : un conteneur « exited » sous l'une d'elles a donc été arrêté par un docker stop
    if [[ "$STATUS" == "exited" && $arret_tolere -eq 1 ]]; then
        POLITIQUE=$(timeout 15 docker inspect --format '{{.HostConfig.RestartPolicy.Name}}' "$conteneur" 2>/dev/null)
        if [[ "$POLITIQUE" == "unless-stopped" || "$POLITIQUE" == "always" ]]; then
            CONTENEURS_ARRETES+=("$conteneur")
            continue
        fi
    fi

    if [[ "$STATUS" != "running" ]]; then
        CONTENEURS_KO+=("$conteneur (status: $STATUS)")
        continue
    fi

    HEALTH=$(timeout 15 docker inspect --format '{{.State.Health.Status}}' "$conteneur" 2>/dev/null)
    if [[ -n "$HEALTH" && "$HEALTH" != "healthy" ]]; then
        CONTENEURS_KO+=("$conteneur (health: $HEALTH)")
    else
        CONTENEURS_OK+=("$conteneur")
    fi
done

TOTAL=${#CONTENEURS[@]}
NB_OK=${#CONTENEURS_OK[@]}
NB_KO=${#CONTENEURS_KO[@]}
KO_LIST=$(printf '%s, ' "${CONTENEURS_KO[@]}" | sed 's/, $//')
ARRETES_LIST=$(printf '%s, ' "${CONTENEURS_ARRETES[@]}" | sed 's/, $//')
PERFDATA="containers_ok=$NB_OK;$TOTAL;$TOTAL;0;$TOTAL"

if [[ "$NB_KO" -eq 0 && ${#CONTENEURS_ARRETES[@]} -gt 0 ]]; then
    echo "OK - Aucun conteneur en anomalie ($NB_OK/$TOTAL sains), arrêt volontaire : $ARRETES_LIST | $PERFDATA"
    exit $OK
elif [[ "$NB_KO" -eq 0 ]]; then
    echo "OK - Tous les conteneurs sont sains ($NB_OK/$TOTAL) | $PERFDATA"
    exit $OK
else
    echo "CRITICAL - $NB_KO/$TOTAL conteneur(s) en anomalie: $KO_LIST | $PERFDATA"
    exit $CRITICAL
fi
