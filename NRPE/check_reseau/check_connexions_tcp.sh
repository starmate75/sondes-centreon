#!/usr/bin/env bash
# =============================================================================
# NOM         : check_connexions_tcp.sh
# DESCRIPTION : Vérifie le nombre de connexions TCP par état (ESTABLISHED, TIME_WAIT, etc.)
# USAGE       : check_connexions_tcp.sh [-s <state>] [-w <warn>] [-c <crit>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification des connexions ESTABLISHED :
#   ./check_connexions_tcp.sh
#
#   Vérification des connexions TIME_WAIT avec seuils personnalisés :
#   ./check_connexions_tcp.sh -s TIME_WAIT -w 500 -c 2000
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_connexions_tcp.sh -s $_SERVICETCPSTATE$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_connexions_tcp]=/usr/lib/nagios/plugins/check_connexions_tcp.sh -s $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_connexions_tcp -a $_SERVICETCPSTATE$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_connexions_tcp : /usr/lib/nagios/plugins/check_connexions_tcp.sh -s $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_connexions_tcp!$_SERVICETCPSTATE$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# --- Codes de retour Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
TIMEOUT=10
WARN=1000
CRIT=5000
etat_cible="ESTABLISHED"

# --- Affichage de l'aide ---
afficher_aide() {
    echo "Usage: $(basename "$0") [-s <state>] [-w <warn>] [-c <crit>] [-t <timeout>]"
    echo ""
    echo "Options :"
    echo "  -s  État TCP sur lequel appliquer les seuils (défaut: ESTABLISHED)"
    echo "      Valeurs possibles : ESTABLISHED, TIME_WAIT, CLOSE_WAIT, SYN_RECV"
    echo "  -w  Seuil warning en nombre de connexions  (défaut: ${WARN})"
    echo "  -c  Seuil critical en nombre de connexions (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes                    (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
}

# --- Lecture des arguments ---
while getopts "s:w:c:t:h" opt; do
    case "${opt}" in
        s) etat_cible="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) afficher_aide; exit ${UNKNOWN} ;;
        *) echo "UNKNOWN - Option invalide"; afficher_aide; exit ${UNKNOWN} ;;
    esac
done

# --- Détection de la commande disponible : ss (préféré) ou netstat ---
if command -v ss > /dev/null 2>&1; then
    commande_tcp="ss -tan"
elif command -v netstat > /dev/null 2>&1; then
    commande_tcp="netstat -tan"
else
    echo "UNKNOWN - Ni 'ss' ni 'netstat' ne sont disponibles sur ce système"
    exit ${UNKNOWN}
fi

# --- Collecte des connexions TCP avec timeout ---
sortie_tcp=$(timeout "${TIMEOUT}" ${commande_tcp} 2>&1)
code_retour=$?

if [[ "${code_retour}" -ne 0 ]]; then
    echo "UNKNOWN - Échec de la commande '${commande_tcp}' (code: ${code_retour})"
    exit ${UNKNOWN}
fi

# --- Comptage par état ---
# La sortie de ss/netstat contient l'état en 1ère colonne (après l'en-tête)
nb_established=$(echo "${sortie_tcp}" | grep -c "ESTAB\|ESTABLISHED" || true)
nb_time_wait=$(echo "${sortie_tcp}" | grep -c "TIME-WAIT\|TIME_WAIT" || true)
nb_close_wait=$(echo "${sortie_tcp}" | grep -c "CLOSE-WAIT\|CLOSE_WAIT" || true)
nb_syn_recv=$(echo "${sortie_tcp}" | grep -c "SYN-RECV\|SYN_RECV" || true)

# --- Sélection de la valeur à évaluer selon l'état cible ---
case "${etat_cible^^}" in
    ESTABLISHED)  valeur_cible=${nb_established} ;;
    TIME_WAIT)    valeur_cible=${nb_time_wait} ;;
    CLOSE_WAIT)   valeur_cible=${nb_close_wait} ;;
    SYN_RECV)     valeur_cible=${nb_syn_recv} ;;
    *)
        echo "UNKNOWN - État TCP inconnu : '${etat_cible}'. Valeurs acceptées : ESTABLISHED, TIME_WAIT, CLOSE_WAIT, SYN_RECV"
        exit ${UNKNOWN}
        ;;
esac

# --- Construction des perfdata ---
perfdata=""
for paire in "ESTABLISHED:${nb_established}" "TIME_WAIT:${nb_time_wait}" "CLOSE_WAIT:${nb_close_wait}" "SYN_RECV:${nb_syn_recv}"; do
    nom="${paire%%:*}"
    seuils=""
    [[ "${nom}" == "${etat_cible^^}" ]] && seuils=";${WARN};${CRIT}"
    perfdata+="'${nom,,}'=${paire##*:}${seuils} "
done

# --- Message de statut ---
message="ESTABLISHED=${nb_established} TIME_WAIT=${nb_time_wait} CLOSE_WAIT=${nb_close_wait} SYN_RECV=${nb_syn_recv} (seuils sur ${etat_cible})"

# --- Évaluation des seuils ---
if [[ "${valeur_cible}" -ge "${CRIT}" ]]; then
    echo "CRITICAL - Connexions TCP : ${message} | ${perfdata}"
    exit ${CRITICAL}
elif [[ "${valeur_cible}" -ge "${WARN}" ]]; then
    echo "WARNING - Connexions TCP : ${message} | ${perfdata}"
    exit ${WARNING}
else
    echo "OK - Connexions TCP : ${message} | ${perfdata}"
    exit ${OK}
fi
