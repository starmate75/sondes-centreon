#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_echeance_abonnement.sh
# Description : Jours restants avant l'échéance d'un abonnement dont le
#               fournisseur n'offre aucune API exploitable (VPN, licences,
#               hébergements…). La date est fournie en argument, depuis une
#               macro de service : elle se met à jour dans l'interface Centreon
#               à chaque renouvellement, sans toucher à la sonde.
# Date        : 2026-10-11
# Version     : 1.0
# Usage       : ./check_echeance_abonnement.sh -d <AAAA-MM-JJ|JJ/MM/AAAA>
#               [-n <nom>] [-w <jours>] [-c <jours>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

export LC_ALL=C

nom="Abonnement"
echeance=""
seuil_warning=180
seuil_critical=30

usage() {
    echo "Usage: $(basename "$0") -d <AAAA-MM-JJ|JJ/MM/AAAA> [-n <nom>] [-w <jours>] [-c <jours>]"
    echo "  -d  date d'échéance de l'abonnement"
    echo "  -n  nom affiché dans la sortie (défaut : Abonnement)"
    echo "  -w  WARNING sous ce nombre de jours restants (défaut : 180, soit 6 mois)"
    echo "  -c  CRITICAL sous ce nombre de jours restants (défaut : 30, soit 1 mois)"
}

while getopts "d:n:w:c:h" opt; do
    case $opt in
        d) echeance="$OPTARG" ;;
        n) nom="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        h) usage; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "${echeance}" ]] && { echo "UNKNOWN - Date d'échéance manquante (-d), à renseigner dans la macro ECHEANCE du service"; exit $UNKNOWN; }
[[ "${seuil_warning}"  =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Seuil warning invalide : ${seuil_warning}"; exit $UNKNOWN; }
[[ "${seuil_critical}" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Seuil critical invalide : ${seuil_critical}"; exit $UNKNOWN; }

# Le format français est accepté car la date est saisie à la main dans l'interface
if [[ "${echeance}" =~ ^([0-9]{2})/([0-9]{2})/([0-9]{4})$ ]]; then
    echeance="${BASH_REMATCH[3]}-${BASH_REMATCH[2]}-${BASH_REMATCH[1]}"
fi
[[ "${echeance}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "UNKNOWN - Date d'échéance illisible : ${echeance} (attendu AAAA-MM-JJ ou JJ/MM/AAAA)"; exit $UNKNOWN; }

# Calcul en UTC : en heure locale, un changement d'heure entre aujourd'hui et
# l'échéance décale la différence d'une heure et l'arrondi perd un jour
ts_echeance=$(TZ=UTC date -d "${echeance}" +%s 2>/dev/null) || { echo "UNKNOWN - Date d'échéance inexistante : ${echeance}"; exit $UNKNOWN; }
# date -d accepte 2029-02-30 sans broncher : on vérifie que la date relue est identique
[[ "$(TZ=UTC date -d "@${ts_echeance}" +%F)" == "${echeance}" ]] || { echo "UNKNOWN - Date d'échéance inexistante : ${echeance}"; exit $UNKNOWN; }
ts_aujourdhui=$(TZ=UTC date -d "$(date +%F)" +%s)

jours=$(( (ts_echeance - ts_aujourdhui) / 86400 ))
date_fr=$(TZ=UTC date -d "@${ts_echeance}" +%d/%m/%Y)
perfdata="'jours_restants'=${jours}d;${seuil_warning};${seuil_critical};;"

if (( jours < 0 )); then
    echo "CRITICAL - ${nom} expiré depuis $(( -jours )) jour(s) (échéance ${date_fr}) | ${perfdata}"
    exit $CRITICAL
elif (( jours < seuil_critical )); then
    echo "CRITICAL - ${nom} : ${jours} jour(s) restant(s), échéance ${date_fr} | ${perfdata}"
    exit $CRITICAL
elif (( jours < seuil_warning )); then
    echo "WARNING - ${nom} : ${jours} jour(s) restant(s), échéance ${date_fr} | ${perfdata}"
    exit $WARNING
else
    echo "OK - ${nom} : ${jours} jours restants, échéance ${date_fr} | ${perfdata}"
    exit $OK
fi
