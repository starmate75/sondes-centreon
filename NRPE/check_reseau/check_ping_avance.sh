#!/usr/bin/env bash
# =============================================================================
# NOM         : check_ping_avance.sh
# DESCRIPTION : Vérifie la latence, le jitter et le taux de perte de paquets via ping
# USAGE       : check_ping_avance.sh -H <host> [-w <warn_ms>] [-c <crit_ms>] [-W <warn_loss%>] [-C <crit_loss%>] [-n <nb_pings>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : motifs de case entre guillemets
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification basique :
#   ./check_ping_avance.sh -H 192.0.2.185
#
#   Avec seuils de latence et perte de paquets :
#   ./check_ping_avance.sh -H 192.0.2.185 -w 50 -c 200 -W 5 -C 20
#
#   Avec nombre de pings personnalisé :
#   ./check_ping_avance.sh -H 192.0.2.185 -n 20 -w 100 -c 500
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_ping_avance.sh -H $HOSTADDRESS$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_ping_avance]=/usr/lib/nagios/plugins/check_ping_avance.sh -H $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_ping_avance -a $HOSTADDRESS$ $_SERVICEWARNING$ $_SERVICECRITICAL$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_ping_avance : /usr/lib/nagios/plugins/check_ping_avance.sh -H $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_ping_avance!$HOSTADDRESS$!$_SERVICEWARNING$!$_SERVICECRITICAL$
#
# =============================================================================
# =============================================================================

# --- Codes de retour Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
TIMEOUT=30
WARN=50
CRIT=200
PL_WARN=5
PL_CRIT=20
NB_PINGS=10
hote=""

# --- Affichage de l'aide ---
afficher_aide() {
    echo "Usage: $(basename "$0") -H <host> [-w <warn_ms>] [-c <crit_ms>] [-W <warn_loss%>] [-C <crit_loss%>] [-n <nb_pings>] [-t <timeout>]"
    echo ""
    echo "Options :"
    echo "  -H  Hôte cible obligatoire"
    echo "  -w  Seuil warning latence en ms     (défaut: ${WARN})"
    echo "  -c  Seuil critical latence en ms    (défaut: ${CRIT})"
    echo "  -W  Seuil warning perte paquets %   (défaut: ${PL_WARN})"
    echo "  -C  Seuil critical perte paquets %  (défaut: ${PL_CRIT})"
    echo "  -n  Nombre de pings                 (défaut: ${NB_PINGS})"
    echo "  -t  Timeout en secondes             (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
}

# --- Lecture des arguments ---
while getopts "H:w:c:W:C:n:t:h" opt; do
    case "${opt}" in
        H) hote="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        W) PL_WARN="${OPTARG}" ;;
        C) PL_CRIT="${OPTARG}" ;;
        n) NB_PINGS="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) afficher_aide; exit ${UNKNOWN} ;;
        *) echo "UNKNOWN - Option invalide"; afficher_aide; exit ${UNKNOWN} ;;
    esac
done

# --- Vérification des paramètres obligatoires ---
if [[ -z "${hote}" ]]; then
    echo "UNKNOWN - Hôte manquant (-H)"
    exit ${UNKNOWN}
fi

# --- Exécution du ping avec timeout ---
sortie_ping=$(LC_ALL=C timeout "${TIMEOUT}" ping -c "${NB_PINGS}" -q "${hote}" 2>&1)
code_retour=$?

# Timeout expiré
if [[ "${code_retour}" -eq 124 ]]; then
    echo "CRITICAL - Timeout (${TIMEOUT}s) atteint lors du ping vers ${hote} | latency=0;${WARN};${CRIT} jitter=0 loss=100;${PL_WARN};${PL_CRIT}"
    exit ${CRITICAL}
fi

# Vérification que la sortie contient des statistiques utilisables
if ! echo "${sortie_ping}" | grep -q "packets transmitted"; then
    echo "CRITICAL - Impossible de joindre ${hote} ou hôte inconnu | latency=0;${WARN};${CRIT} jitter=0 loss=100;${PL_WARN};${PL_CRIT}"
    exit ${CRITICAL}
fi

# --- Extraction du taux de perte de paquets ---
# Ligne exemple : "10 packets transmitted, 10 received, 0% packet loss"
perte=$(echo "${sortie_ping}" | grep "packet loss" | grep -oE '[0-9.]+%' | tr -d '%')
if [[ -z "${perte}" ]]; then
    perte=100
fi

# --- Extraction des statistiques rtt (min/avg/max/mdev) ---
# Ligne exemple : "rtt min/avg/max/mdev = 0.425/0.512/0.634/0.069 ms"
ligne_rtt=$(echo "${sortie_ping}" | grep -E "^rtt|^round-trip")

if [[ -z "${ligne_rtt}" ]]; then
    # Perte totale de paquets : pas de statistiques rtt disponibles
    latence_moyenne=0
    latence_min=0
    latence_max=0
else
    # Extraction des valeurs min/avg/max depuis la ligne rtt
    stats_rtt=$(echo "${ligne_rtt}" | grep -oE '[0-9]+\.[0-9]+/[0-9]+\.[0-9]+/[0-9]+\.[0-9]+')
    latence_min=$(echo "${stats_rtt}" | cut -d'/' -f1)
    latence_moyenne=$(echo "${stats_rtt}" | cut -d'/' -f2)
    latence_max=$(echo "${stats_rtt}" | cut -d'/' -f3)
fi

# --- Calcul du jitter : (max - min) / 2 ---
# Utilisation de bc pour l'arithmétique flottante
jitter=$(LC_ALL=C awk -v a="${latence_min:-0}" -v b="${latence_max:-0}" 'BEGIN { printf "%.3f", (b - a) / 2 }')

# Valeurs entières pour les comparaisons de seuils

# --- Construction des perfdata ---
perfdata="'latency'=${latence_moyenne}ms;${WARN};${CRIT} 'jitter'=${jitter}ms 'loss'=${perte}%;${PL_WARN};${PL_CRIT}"

# --- Message de statut ---
message="Hôte=${hote} Latence=${latence_moyenne}ms Jitter=${jitter}ms Perte=${perte}%"

# --- Évaluation des seuils (CRITICAL l'emporte sur WARNING) ---
statut=${OK}
raisons=()

# Les pertes et latences sont décimales (« 33.3333% »)
au_moins() { LC_ALL=C awk -v v="$1" -v s="$2" 'BEGIN { exit !(v + 0 >= s + 0) }'; }
if au_moins "${perte}" "${PL_CRIT}"; then
    statut=${CRITICAL}
    raisons+=("Perte paquets CRITIQUE : ${perte}% >= ${PL_CRIT}%")
elif au_moins "${perte}" "${PL_WARN}"; then
    [[ "${statut}" -lt "${WARNING}" ]] && statut=${WARNING}
    raisons+=("Perte paquets WARNING : ${perte}% >= ${PL_WARN}%")
fi

if au_moins "${latence_moyenne}" "${CRIT}"; then
    statut=${CRITICAL}
    raisons+=("Latence CRITIQUE : ${latence_moyenne}ms >= ${CRIT}ms")
elif au_moins "${latence_moyenne}" "${WARN}"; then
    [[ "${statut}" -lt "${WARNING}" ]] && statut=${WARNING}
    raisons+=("Latence WARNING : ${latence_moyenne}ms >= ${WARN}ms")
fi

# --- Affichage du résultat final ---
case "${statut}" in
    "${CRITICAL}")
        echo "CRITICAL - ${message} | ${perfdata}"
        exit ${CRITICAL}
        ;;
    "${WARNING}")
        echo "WARNING - ${message} | ${perfdata}"
        exit ${WARNING}
        ;;
    *)
        echo "OK - ${message} | ${perfdata}"
        exit ${OK}
        ;;
esac
