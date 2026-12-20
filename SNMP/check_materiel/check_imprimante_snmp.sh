#!/usr/bin/env bash
# =============================================================================
# NOM         : check_imprimante_snmp.sh
# DESCRIPTION : Surveille une imprimante via SNMP (Printer MIB RFC 3805)
# USAGE       : check_imprimante_snmp.sh -H <host> [-C <community>] [-w <warn_toner>]
#               [-c <crit_toner>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec communauté SNMP par défaut :
#   ./check_imprimante_snmp.sh -H 10.172.120.162
#
#   Avec communauté personnalisée et seuils :
#   ./check_imprimante_snmp.sh -H 10.172.120.162 -C monitorread -w 20 -c 10
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_imprimante_snmp.sh -H $HOSTADDRESS$ -C $_HOSTSNMPCOMMUNITY$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_imprimante_snmp]=/usr/lib/nagios/plugins/check_imprimante_snmp.sh -H $ARG1$ -C $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_imprimante_snmp -a $HOSTADDRESS$ $_HOSTSNMPCOMMUNITY$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_imprimante_snmp : /usr/lib/nagios/plugins/check_imprimante_snmp.sh -H $ARG1$ -C $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   check_imprimante_snmp!$HOSTADDRESS$!$_HOSTSNMPCOMMUNITY$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME=$(basename "$0")
readonly VERSION="1.0"

# OIDs Printer MIB (RFC 3805)
readonly OID_PRINTER_STATUS="1.3.6.1.2.1.25.3.5.1.1.1"
readonly OID_TONER_MAX="1.3.6.1.2.1.43.11.1.1.8.1.1"
readonly OID_TONER_CURRENT="1.3.6.1.2.1.43.11.1.1.9.1.1"
readonly OID_INPUT_STATUS="1.3.6.1.2.1.43.8.2.1.10.1.1"
readonly OID_INPUT_MAX="1.3.6.1.2.1.43.8.2.1.9.1.1"
readonly OID_INPUT_CURRENT="1.3.6.1.2.1.43.8.2.1.10.1.1"

# Valeurs par défaut
WARN=20
CRIT=10
TIMEOUT=10
HOST=""
COMMUNITY="public"

usage() {
    echo "Usage: ${PROGNAME} -H <host> [-C <community>] [-w <warn_toner%>] [-c <crit_toner%>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -H  Adresse IP de l'imprimante"
    echo "  -C  Communauté SNMP (défaut: ${COMMUNITY})"
    echo "  -w  Seuil WARNING toner % (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL toner % (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "H:C:w:c:t:h" opt; do
    case "${opt}" in
        H) HOST="${OPTARG}" ;;
        C) COMMUNITY="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if [[ -z "${HOST}" ]]; then
    echo "UNKNOWN - Hôte manquant (-H)"
    exit $UNKNOWN
fi

if ! command -v snmpget &>/dev/null; then
    echo "UNKNOWN - Commande 'snmpget' introuvable (paquet snmp requis)"
    exit $UNKNOWN
fi

# Statut imprimante (hrPrinterStatus)
# 1=other 2=unknown 3=idle 4=printing 5=warmup
printer_status=$(timeout "${TIMEOUT}" snmpget -v2c -c "${COMMUNITY}" -OvqU \
    "${HOST}" "${OID_PRINTER_STATUS}" 2>/dev/null) || {
    echo "CRITICAL - Imprimante inaccessible via SNMP (${HOST})"
    exit $CRITICAL
}

printer_status=$(echo "${printer_status}" | tr -d ' ')

case "${printer_status}" in
    1) statut_txt="Autre" ;;
    2) statut_txt="Inconnu" ;;
    3) statut_txt="Inactif (idle)" ;;
    4) statut_txt="En impression" ;;
    5) statut_txt="Préchauffage" ;;
    *) statut_txt="Code: ${printer_status}" ;;
esac

# Niveau toner
toner_max=$(timeout "${TIMEOUT}" snmpget -v2c -c "${COMMUNITY}" -OvqU \
    "${HOST}" "${OID_TONER_MAX}" 2>/dev/null | tr -d ' ') || toner_max="-1"
toner_current=$(timeout "${TIMEOUT}" snmpget -v2c -c "${COMMUNITY}" -OvqU \
    "${HOST}" "${OID_TONER_CURRENT}" 2>/dev/null | tr -d ' ') || toner_current="-1"

toner_pct="-1"
toner_info="toner non mesurable"
if [[ "${toner_max}" =~ ^[0-9]+$ ]] && [[ "${toner_current}" =~ ^[0-9]+$ ]] && (( toner_max > 0 )); then
    toner_pct=$(( toner_current * 100 / toner_max ))
    toner_info="Toner: ${toner_pct}%"
elif [[ "${toner_current}" == "-2" ]]; then
    toner_info="Toner: capacité inconnue"
fi

# Niveau papier (première cassette)
papier_max=$(timeout "${TIMEOUT}" snmpget -v2c -c "${COMMUNITY}" -OvqU \
    "${HOST}" "${OID_INPUT_MAX}" 2>/dev/null | tr -d ' ') || papier_max="-1"
papier_current=$(timeout "${TIMEOUT}" snmpget -v2c -c "${COMMUNITY}" -OvqU \
    "${HOST}" "${OID_INPUT_CURRENT}" 2>/dev/null | tr -d ' ') || papier_current="-1"

papier_pct="-1"
if [[ "${papier_max}" =~ ^[0-9]+$ ]] && [[ "${papier_current}" =~ ^[0-9]+$ ]] && (( papier_max > 0 )); then
    papier_pct=$(( papier_current * 100 / papier_max ))
fi

perfdata="'toner_pct'=${toner_pct}%;${WARN};${CRIT};0;100 'papier_pct'=${papier_pct}%"

# Évaluation des seuils toner
if [[ "${toner_pct}" =~ ^[0-9]+$ ]]; then
    if (( toner_pct < CRIT )); then
        echo "CRITICAL - ${toner_info} (critique), Statut: ${statut_txt} | ${perfdata}"
        exit $CRITICAL
    elif (( toner_pct < WARN )); then
        echo "WARNING - ${toner_info} (faible), Statut: ${statut_txt} | ${perfdata}"
        exit $WARNING
    fi
fi

echo "OK - Statut: ${statut_txt}, ${toner_info}, Papier: ${papier_pct}% | ${perfdata}"
exit $OK
