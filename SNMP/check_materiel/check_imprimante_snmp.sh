#!/usr/bin/env bash
# =============================================================================
# NOM         : check_imprimante_snmp.sh
# DESCRIPTION : Surveille une imprimante via SNMP (Printer MIB RFC 3805)
# USAGE       : check_imprimante_snmp.sh -H <host> [-C <community>] [-w <warn_toner>]
#               [-c <crit_toner>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec communauté SNMP par défaut :
#   ./check_imprimante_snmp.sh -H 192.0.2.162
#
#   Avec communauté personnalisée et seuils :
#   ./check_imprimante_snmp.sh -H 192.0.2.162 -C monitorread -w 20 -c 10
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_imprimante_snmp.sh -H $HOSTADDRESS$ -C $_HOSTSNMPCOMMUNITY$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_imprimante_snmp]=/usr/lib/nagios/plugins/check_imprimante_snmp.sh -H $ARG1$ -C $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_imprimante_snmp -a $HOSTADDRESS$ $_HOSTSNMPCOMMUNITY$ $_SERVICEWARNING$ $_SERVICECRITICAL$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_imprimante_snmp : /usr/lib/nagios/plugins/check_imprimante_snmp.sh -H $ARG1$ -C $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   check_imprimante_snmp!$HOSTADDRESS$!$_HOSTSNMPCOMMUNITY$!$_SERVICEWARNING$!$_SERVICECRITICAL$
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

# OIDs Printer MIB (RFC 3805)
readonly OID_PRINTER_STATUS="1.3.6.1.2.1.25.3.5.1.1.1"
readonly OID_TONER_MAX="1.3.6.1.2.1.43.11.1.1.8.1"
readonly OID_TONER_CURRENT="1.3.6.1.2.1.43.11.1.1.9.1"
readonly OID_TONER_NOM="1.3.6.1.2.1.43.11.1.1.6.1"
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
printer_status=$(timeout "${TIMEOUT}" snmpget -v2c -c "${COMMUNITY}" -OvqUe \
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

# Tous les consommables (une ligne par cartouche, tambour ou bac de récupération) :
# le plus bas décide. La MIB donne pour un bac la place restante, même lecture donc.
lire_colonne() {
    timeout "${TIMEOUT}" snmpwalk -v2c -c "${COMMUNITY}" -OnqU "${HOST}" "$1" 2>/dev/null \
        | sed -E 's/^[^ ]*\.([0-9]+) +"?([^"]*)"?$/\1|\2/'
}
toner_pct=""
toner_info="Consommables: niveau non publié"
nb_consommables=0
declare -A capacites=() noms=()
while IFS='|' read -r index valeur; do [[ -n "${index}" ]] && capacites[$index]="${valeur// /}"; done <<< "$(lire_colonne "${OID_TONER_MAX}")"
while IFS='|' read -r index valeur; do [[ -n "${index}" ]] && noms[$index]="${valeur}"; done <<< "$(lire_colonne "${OID_TONER_NOM}")"
while IFS='|' read -r index niveau; do
    niveau="${niveau// /}"
    [[ -z "${index}" ]] && continue
    # Niveaux négatifs : -2 inconnu, -3 « il en reste » sans quantité
    [[ "${niveau}" =~ ^[0-9]+$ && "${capacites[$index]:-}" =~ ^[1-9][0-9]*$ ]] || continue
    nb_consommables=$(( nb_consommables + 1 ))
    pct=$(( niveau * 100 / capacites[$index] ))
    if [[ -z "${toner_pct}" ]] || (( pct < toner_pct )); then
        toner_pct=${pct}
        nom="${noms[$index]:-consommable ${index}}"
        toner_info="${nom:0:40}: ${pct}%"
    fi
done <<< "$(lire_colonne "${OID_TONER_CURRENT}")"
(( nb_consommables > 1 )) && toner_info+=" (le plus bas de ${nb_consommables})"

# Niveau papier (première cassette)
papier_max=$(timeout "${TIMEOUT}" snmpget -v2c -c "${COMMUNITY}" -OvqUe \
    "${HOST}" "${OID_INPUT_MAX}" 2>/dev/null | tr -d ' ') || papier_max="-1"
papier_current=$(timeout "${TIMEOUT}" snmpget -v2c -c "${COMMUNITY}" -OvqUe \
    "${HOST}" "${OID_INPUT_CURRENT}" 2>/dev/null | tr -d ' ') || papier_current="-1"

papier_pct=""
if [[ "${papier_max}" =~ ^[0-9]+$ ]] && [[ "${papier_current}" =~ ^[0-9]+$ ]] && (( papier_max > 0 )); then
    papier_pct=$(( papier_current * 100 / papier_max ))
fi

perfdata=""
[[ -n "${toner_pct}" ]] && perfdata+="'toner_pct'=${toner_pct}%;${WARN}:;${CRIT}:;0;100 "
[[ -n "${papier_pct}" ]] && perfdata+="'papier_pct'=${papier_pct}%;;;0;100"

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

papier_info="non publié"
[[ -n "${papier_pct}" ]] && papier_info="${papier_pct}%"
if [[ -z "${toner_pct}" ]]; then
    echo "UNKNOWN - Statut: ${statut_txt}, ${toner_info}, Papier: ${papier_info} | ${perfdata}"
    exit $UNKNOWN
fi
echo "OK - Statut: ${statut_txt}, ${toner_info}, Papier: ${papier_info} | ${perfdata}"
exit $OK
