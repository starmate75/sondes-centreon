#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cpu_ram_docker.sh
# Description : Surveille la consommation CPU et RAM d'un conteneur Docker ; avec -a, un conteneur
#               arrêté volontairement (docker stop) est considéré comme normal
# Date        : 2026-12-22
# Version     : 2.2
# Usage       : ./check_cpu_ram_docker.sh -n <conteneur> [-w <warn_cpu>] [-c <crit_cpu>] [-W <warn_ram>] [-C <crit_ram>] [-a]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (CPU 70%/90%, RAM 70%/90%) :
#   ./check_cpu_ram_docker.sh -n mon_conteneur
#
#   Conteneur éteint hors usage (seul un arrêt non voulu alerte) :
#   ./check_cpu_ram_docker.sh -n server -a
#
#   Avec seuils personnalisés :
#   ./check_cpu_ram_docker.sh -n nginx -w 60 -c 80 -W 70 -C 90
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_cpu_ram_docker.sh -n $_SERVICECONTAINER$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_cpu_ram_docker]=/usr/lib/nagios/plugins/check_cpu_ram_docker.sh -n $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_cpu_ram_docker -a $_SERVICECONTAINER$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_cpu_ram_docker : /usr/lib/nagios/plugins/check_cpu_ram_docker.sh -n $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_cpu_ram_docker!$_SERVICECONTAINER$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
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
    echo "Usage : $(basename "$0") -n <conteneur> [-w <warn_cpu>] [-c <crit_cpu>] [-W <warn_ram>] [-C <crit_ram>]"
    echo ""
    echo "  -n  Nom du conteneur Docker (obligatoire)"
    echo "  -w  Seuil WARNING CPU en % (défaut: 70)"
    echo "  -c  Seuil CRITICAL CPU en % (défaut: 90)"
    echo "  -W  Seuil WARNING RAM en % (défaut: 70)"
    echo "  -C  Seuil CRITICAL RAM en % (défaut: 90)"
    echo "  -a  Arrêt volontaire toléré : un conteneur arrêté par docker stop est considéré comme normal"
    echo "  -h  Afficher cette aide"
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
conteneur=""
warn_cpu=70
crit_cpu=90
warn_ram=70
crit_ram=90
arret_tolere=0

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "n:w:c:W:C:ah" opt; do
    case $opt in
        n) conteneur="$OPTARG" ;;
        a) arret_tolere=1 ;;
        w) warn_cpu="$OPTARG" ;;
        c) crit_cpu="$OPTARG" ;;
        W) warn_ram="$OPTARG" ;;
        C) crit_ram="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${conteneur:-}" ]] && { echo "UNKNOWN - Nom du conteneur manquant (-n)"; exit $UNKNOWN; }

# ── Vérification que le conteneur tourne ──────────────────────────────────
if ! actifs=$(timeout 15 docker ps --format '{{.Names}}' 2>/dev/null); then
    echo "UNKNOWN - Démon Docker inaccessible ou sans réponse"
    exit $UNKNOWN
fi
if ! grep -qxF "${conteneur}" <<< "$actifs"; then
    # Avec une politique unless-stopped ou always, Docker relance de lui-même un conteneur qui
    # plante : un conteneur « exited » sous l'une d'elles a donc été arrêté par un docker stop.
    # Pas de perfdata : un zéro fictif fausserait les graphes.
    if [[ $arret_tolere -eq 1 ]]; then
        etat=$(timeout 15 docker inspect --format '{{.State.Status}}' "$conteneur" 2>/dev/null)
        politique=$(timeout 15 docker inspect --format '{{.HostConfig.RestartPolicy.Name}}' "$conteneur" 2>/dev/null)
        if [[ "$etat" == "exited" && ( "$politique" == "unless-stopped" || "$politique" == "always" ) ]]; then
            echo "OK - Le conteneur $conteneur est arrêté volontairement, rien à mesurer"
            exit $OK
        fi
    fi
    echo "CRITICAL - Le conteneur $conteneur n'est pas en cours d'exécution"
    exit $CRITICAL
fi

# ── Récupération des stats (--no-stream pour une capture instantanée) ─────
STATS=$(timeout 15 docker stats --no-stream --format "{{.CPUPerc}},{{.MemPerc}}" "$conteneur" 2>/dev/null)

if [[ -z "$STATS" ]]; then
    echo "UNKNOWN - Impossible de récupérer les statistiques du conteneur $conteneur"
    exit $UNKNOWN
fi

CPU=$(echo "$STATS" | cut -d',' -f1 | tr -d '%')
RAM=$(echo "$STATS" | cut -d',' -f2 | tr -d '%')

PERFDATA="cpu=${CPU}%;${warn_cpu};${crit_cpu};0;100 ram=${RAM}%;${warn_ram};${crit_ram};0;100"

ETAT=0
MSG="OK - CPU: ${CPU}%, RAM: ${RAM}%"

if LC_ALL=C awk -v a="$CPU" -v b="$crit_cpu" 'BEGIN { exit !(a + 0 > b + 0) }' || LC_ALL=C awk -v a="$RAM" -v b="$crit_ram" 'BEGIN { exit !(a + 0 > b + 0) }'; then
    ETAT=2
    MSG="CRITICAL - CPU: ${CPU}%, RAM: ${RAM}%"
elif LC_ALL=C awk -v a="$CPU" -v b="$warn_cpu" 'BEGIN { exit !(a + 0 > b + 0) }' || LC_ALL=C awk -v a="$RAM" -v b="$warn_ram" 'BEGIN { exit !(a + 0 > b + 0) }'; then
    ETAT=1
    MSG="WARNING - CPU: ${CPU}%, RAM: ${RAM}%"
fi

echo "$MSG | $PERFDATA"
exit $ETAT
