#!/usr/bin/env bash
# =============================================================================
# NOM         : check_onduleur_nut.sh
# DESCRIPTION : Surveille un onduleur via NUT (Network UPS Tools)
# USAGE       : check_onduleur_nut.sh -H <host> -u <ups_name> [-w <warn_charge>]
#               [-c <crit_charge>] [-W <warn_autonomie>] [-C <crit_autonomie>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification d'un onduleur local :
#   ./check_onduleur_nut.sh -H localhost -u ups
#
#   Avec seuils personnalisés (charge et autonomie) :
#   ./check_onduleur_nut.sh -H localhost -u myups -w 40 -c 20 -W 20 -C 5
#
#   Onduleur distant :
#   ./check_onduleur_nut.sh -H 192.0.2.185 -u ups -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_onduleur_nut.sh -H $HOSTADDRESS$ -u $_SERVICEUPSNAME$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_onduleur_nut]=/usr/lib/nagios/plugins/check_onduleur_nut.sh -H $ARG1$ -u $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_onduleur_nut -a $HOSTADDRESS$ $_SERVICEUPSNAME$ $_SERVICEWARNING$ $_SERVICECRITICAL$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_onduleur_nut : /usr/lib/nagios/plugins/check_onduleur_nut.sh -H $ARG1$ -u $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   check_onduleur_nut!$HOSTADDRESS$!$_SERVICEUPSNAME$!$_SERVICEWARNING$!$_SERVICECRITICAL$
#
# =============================================================================
# =============================================================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"
readonly VERSION="1.2"

# Valeurs par défaut
WARN_CHARGE=50
CRIT_CHARGE=20
WARN_AUTO=30
CRIT_AUTO=10
TIMEOUT=10
HOST="localhost"
UPS_NAME=""

usage() {
    echo "Usage: ${PROGNAME} -H <host> -u <ups_name> [-w <warn_charge%>] [-c <crit_charge%>]"
    echo "       [-W <warn_autonomie_min>] [-C <crit_autonomie_min>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -H  Hôte NUT (défaut: localhost)"
    echo "  -u  Nom de l'UPS (ex: ups, myups)"
    echo "  -w  Seuil WARNING charge batterie % (défaut: ${WARN_CHARGE})"
    echo "  -c  Seuil CRITICAL charge batterie % (défaut: ${CRIT_CHARGE})"
    echo "  -W  Seuil WARNING autonomie en minutes (défaut: ${WARN_AUTO})"
    echo "  -C  Seuil CRITICAL autonomie en minutes (défaut: ${CRIT_AUTO})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "H:u:w:c:W:C:t:h" opt; do
    case "${opt}" in
        H) HOST="${OPTARG}" ;;
        u) UPS_NAME="${OPTARG}" ;;
        w) WARN_CHARGE="${OPTARG}" ;;
        c) CRIT_CHARGE="${OPTARG}" ;;
        W) WARN_AUTO="${OPTARG}" ;;
        C) CRIT_AUTO="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if [[ -z "${UPS_NAME}" ]]; then
    echo "UNKNOWN - Nom UPS manquant (-u)"
    exit $UNKNOWN
fi

if ! command -v upsc &>/dev/null; then
    echo "UNKNOWN - Commande 'upsc' introuvable (paquet nut-client requis)"
    exit $UNKNOWN
fi

# Collecte des données UPS
upsc_output=$(timeout "${TIMEOUT}" upsc "${UPS_NAME}@${HOST}" 2>/dev/null) || {
    echo "CRITICAL - Impossible de joindre l'UPS ${UPS_NAME}@${HOST} (timeout ou NUT non disponible)"
    exit $CRITICAL
}

if [[ -z "${upsc_output}" ]]; then
    echo "UNKNOWN - Aucune donnée retournée par upsc"
    exit $UNKNOWN
fi

# Extraction des valeurs
# Plusieurs indicateurs peuvent se suivre : « OL CHRG », « OB DISCHRG LB », « OL RB »
statut=$(sed -n 's/^ups\.status: *//p' <<< "${upsc_output}" | head -1)
charge=$(awk      '/^battery\.charge:/  {print $2; exit}' <<< "${upsc_output}")
autonomie_s=$(awk '/^battery\.runtime:/ {print $2; exit}' <<< "${upsc_output}")
tension=$(awk     '/^output\.voltage:/  {print $2; exit}' <<< "${upsc_output}")

if [[ -z "${statut}" ]]; then
    echo "UNKNOWN - Impossible de lire le statut UPS"
    exit $UNKNOWN
fi

# Conversion autonomie secondes → minutes
autonomie_min=0
if [[ -n "${autonomie_s}" ]]; then
    autonomie_min=$(( ${autonomie_s%%[.,]*} / 60 ))
fi

charge=${charge%%[.,]*}
charge=${charge:-0}
tension=${tension:-0}

# Construction du message perfdata
perfdata="'charge_pct'=${charge}%;${WARN_CHARGE};${CRIT_CHARGE};0;100 'autonomie_min'=${autonomie_min};${WARN_AUTO};${CRIT_AUTO};0; 'tension_v'=${tension}"

# Vrai si l'indicateur figure dans le statut
indicateur() {
    [[ " ${statut} " == *" $1 "* ]]
}

# Batterie faible (LB) : arrêt imminent si le secteur est coupé
if indicateur LB; then
    echo "CRITICAL - Batterie faible ! Statut: ${statut}, Charge: ${charge}%, Autonomie: ${autonomie_min}min | ${perfdata}"
    exit $CRITICAL
fi

# Sur batterie (OB) = sur batterie secteur coupé
if indicateur OB; then
    # Évaluation seuils charge
    if (( charge < CRIT_CHARGE )); then
        echo "CRITICAL - Sur batterie ! Charge critique : ${charge}% (autonomie: ${autonomie_min}min, statut: ${statut}) | ${perfdata}"
        exit $CRITICAL
    elif (( charge < WARN_CHARGE )); then
        echo "WARNING - Sur batterie ! Charge faible : ${charge}% (autonomie: ${autonomie_min}min, statut: ${statut}) | ${perfdata}"
        exit $WARNING
    elif (( autonomie_min < CRIT_AUTO )); then
        echo "CRITICAL - Sur batterie, autonomie critique : ${autonomie_min}min (charge: ${charge}%, statut: ${statut}) | ${perfdata}"
        exit $CRITICAL
    elif (( autonomie_min < WARN_AUTO )); then
        echo "WARNING - Sur batterie, autonomie faible : ${autonomie_min}min (charge: ${charge}%, statut: ${statut}) | ${perfdata}"
        exit $WARNING
    else
        echo "WARNING - Sur batterie (coupure secteur) : ${charge}%, ${autonomie_min}min restantes | ${perfdata}"
        exit $WARNING
    fi
fi

# Onduleur éteint, en surcharge, en dérivation, ou batterie à remplacer :
# la charge n'est plus protégée, même secteur présent
for anomalie in "OFF:sortie coupée" "OVER:surcharge" "BYPASS:en dérivation, charge non protégée" "RB:batterie à remplacer" "ALARM:alarme active"; do
    if indicateur "${anomalie%%:*}"; then
        echo "WARNING - Onduleur : ${anomalie#*:} (statut: ${statut}, charge: ${charge}%) | ${perfdata}"
        exit $WARNING
    fi
done

# Secteur présent (OL = On Line)
if indicateur OL; then
    echo "OK - Sur secteur, statut: ${statut}, Charge: ${charge}%, Autonomie: ${autonomie_min}min, Tension: ${tension}V | ${perfdata}"
    exit $OK
fi

echo "UNKNOWN - Statut UPS non reconnu: ${statut} | ${perfdata}"
exit $UNKNOWN
