#!/usr/bin/env bash
# =============================================================================
# NOM         : check_service_systemd.sh
# DESCRIPTION : Vérifie l'état d'un service systemd (actif, redémarrages, uptime)
# USAGE       : check_service_systemd.sh -s <service> [-r <max_restarts>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# DATE        : 2026-12-22
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification basique d'un service :
#   ./check_service_systemd.sh -s nginx
#
#   Avec seuil de redémarrages :
#   ./check_service_systemd.sh -s mysql -r 5 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_service_systemd.sh -s $_SERVICESERVICE$$ -r $_SERVICEMAXRESTARTS$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_service_systemd]=/usr/lib/nagios/plugins/check_service_systemd.sh -s $ARG1$ -r $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_service_systemd -a $_SERVICESERVICE$$ $_SERVICEMAXRESTARTS$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_service_systemd : /usr/lib/nagios/plugins/check_service_systemd.sh -s $ARG1$ -r $ARG2$
#   Commande Centreon :
#   check_service_systemd!$_SERVICESERVICE$$!$_SERVICEMAXRESTARTS$$
#
# =============================================================================
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Valeurs par défaut
TIMEOUT=10
R_WARN=3
service=""

# Affichage de l'aide
afficher_aide() {
    echo "Usage: $(basename "$0") -s <service> [-r <max_restarts>] [-t <timeout>]"
    echo ""
    echo "Options :"
    echo "  -s <service>       Nom du service systemd (obligatoire)"
    echo "  -r <max_restarts>  Seuil warning pour le nombre de redémarrages (défaut: 3)"
    echo "  -t <timeout>       Délai d'expiration en secondes (défaut: 10)"
    echo "  -h                 Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -s nginx"
    echo "  $(basename "$0") -s mysql -r 5 -t 15"
}

# Parsing des options
while getopts "s:r:t:h" opt; do
    case $opt in
        s) service="$OPTARG" ;;
        r) R_WARN="$OPTARG" ;;
        t) TIMEOUT="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide : -$OPTARG"; exit $UNKNOWN ;;
    esac
done

# Vérification des paramètres obligatoires
[[ -z "${service}" ]] && { echo "UNKNOWN - Le nom du service est obligatoire (-s)"; exit $UNKNOWN; }

# Vérification que systemctl est disponible
if ! command -v systemctl &>/dev/null; then
    echo "UNKNOWN - systemctl non disponible sur ce système"
    exit $UNKNOWN
fi

# Récupération des propriétés du service via systemctl
proprietes=$(timeout "${TIMEOUT}" systemctl show "${service}" \
    --property=ActiveState,SubState,NRestarts,ExecMainStartTimestamp 2>/dev/null)

# Vérification si le service existe
if [[ -z "${proprietes}" ]]; then
    echo "UNKNOWN - Impossible de récupérer les informations du service '${service}'"
    exit $UNKNOWN
fi

# Extraction des valeurs
active_state=$(echo "${proprietes}" | grep '^ActiveState=' | cut -d'=' -f2)
sub_state=$(echo "${proprietes}" | grep '^SubState=' | cut -d'=' -f2)
n_restarts=$(echo "${proprietes}" | grep '^NRestarts=' | cut -d'=' -f2)
start_timestamp=$(echo "${proprietes}" | grep '^ExecMainStartTimestamp=' | cut -d'=' -f2-)

# Vérification que le service est connu de systemd
if [[ "${active_state}" == "inactive" && "${sub_state}" == "dead" ]]; then
    # Distinguer service inconnu d'un service simplement arrêté
    if ! timeout 10 systemctl list-units --all --no-legend 2>/dev/null | grep -q "^  ${service}\.service"; then
        if ! timeout 10 systemctl list-unit-files --no-legend 2>/dev/null | grep -q "^${service}\.service"; then
            echo "UNKNOWN - Service '${service}' introuvable dans systemd"
            exit $UNKNOWN
        fi
    fi
fi

# Valeurs par défaut si vides
n_restarts=${n_restarts:-0}

# Calcul de l'uptime en secondes
uptime_s=0
if [[ -n "${start_timestamp}" && "${start_timestamp}" != "n/a" ]]; then
    # Conversion du timestamp systemd en secondes epoch
    ts_epoch=$(date -d "${start_timestamp}" +%s 2>/dev/null || echo "0")
    maintenant=$(date +%s)
    if [[ "${ts_epoch}" -gt 0 ]]; then
        uptime_s=$(( maintenant - ts_epoch ))
    fi
fi

# Formatage de l'uptime lisible
if [[ "${uptime_s}" -gt 0 ]]; then
    jours=$(( uptime_s / 86400 ))
    heures=$(( (uptime_s % 86400) / 3600 ))
    minutes=$(( (uptime_s % 3600) / 60 ))
    uptime_lisible="${jours}j ${heures}h ${minutes}m"
else
    uptime_lisible="N/A"
fi

# Construction des données de performance
perfdata="'restarts'=${n_restarts};${R_WARN};; 'uptime_s'=${uptime_s}"

# Évaluation de l'état du service
# Service à activation par socket (ssh sur Ubuntu ≥ 22.10) : inactif tant
# qu'aucune connexion n'est arrivée, ce qui est normal si son socket écoute.
# C'est l'état laissé par chaque mise à jour du paquet et chaque démarrage.
if [[ "${active_state}" == "inactive" ]]; then
    sockets=$(timeout "${TIMEOUT}" systemctl show "${service}" --property=TriggeredBy --value 2>/dev/null)
    for socket in ${sockets}; do
        [[ "${socket}" == *.socket ]] || continue
        etat_socket=$(timeout "${TIMEOUT}" systemctl show "${socket}" --property=ActiveState,SubState --value 2>/dev/null | paste -sd/)
        if [[ "${etat_socket}" == "active/listening" ]]; then
            echo "OK - Service '${service}' : en attente de connexion sur ${socket} (activation par socket) | 'restarts'=${n_restarts};${R_WARN};; 'uptime_s'=0"
            exit $OK
        fi
    done
fi

# CRITICAL : service non actif (failed, inactive, dead)
if [[ "${active_state}" != "active" ]]; then
    echo "CRITICAL - Service '${service}' : état=${active_state}/${sub_state} | ${perfdata}"
    exit $CRITICAL
fi

# CRITICAL : sous-état critique (failed, dead, exited avec active_state=active est rare mais possible)
if [[ "${sub_state}" == "failed" || "${sub_state}" == "dead" ]]; then
    echo "CRITICAL - Service '${service}' : actif mais sous-état anormal (${sub_state}) | ${perfdata}"
    exit $CRITICAL
fi

# WARNING : trop de redémarrages
if [[ "${n_restarts}" -gt "${R_WARN}" ]]; then
    echo "WARNING - Service '${service}' : ${n_restarts} redémarrages (seuil: ${R_WARN}), uptime: ${uptime_lisible} | ${perfdata}"
    exit $WARNING
fi

# OK
echo "OK - Service '${service}' : ${active_state}/${sub_state}, ${n_restarts} redémarrage(s), uptime: ${uptime_lisible} | ${perfdata}"
exit $OK
