#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_enregistrement_appels.sh
# Description : Enregistrement des appels dans le parc Sewan, lu dans l'instantané
#               du collecteur en mode étendu (-A). Relève la configuration de
#               chaque compte, ventilée par mode et par statut.
#               recordingMode et recordingStatus sont deux axes indépendants : le
#               mode dit comment on enregistrerait, le statut dit si on enregistre.
#               ALWAYS/DISABLED est la valeur préconfigurée d'un compte qui
#               n'enregistre pas — c'est le cas des 43 comptes du client. La sonde
#               n'alerte donc qu'avec -E, à poser le jour où une obligation
#               d'archivage existe : un poste censé enregistrer et passé à DISABLED
#               ne se voit alors nulle part avant qu'on ne cherche la bande.
# Date        : 2026-12-22
# Version     : 1.4
# Usage       : ./check_sewan_enregistrement_appels.sh [-o <organizationId>] [-d <rep>] [-w <n>] [-c <n>] [-a <mode>] [-F <min>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   État des enregistrements de l'organisation par défaut :
#   ./check_sewan_enregistrement_appels.sh
#
#   Parc où tout compte doté d'un mode ALWAYS doit être actif :
#   ./check_sewan_enregistrement_appels.sh -a ALWAYS -w 1 -c 5
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Nécessite collecte_sewan_endpoints.sh -A dans la crontab.
#   Commande Centreon :
#   $USER1$/check_sewan_enregistrement_appels.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly FRAICHEUR_DEFAUT=30
readonly MAX_DETAIL=15
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3
readonly SEUIL_W_DEFAUT=1
readonly SEUIL_C_DEFAUT=10
readonly MODE_DEFAUT="ALWAYS"
# recordingMode et recordingStatus sont deux axes independants : le mode dit comment on
# enregistrerait, le statut dit si on enregistre. ALWAYS/DISABLED est la valeur preconfiguree
# d un compte qui n enregistre pas — en faire un ecart revenait a signaler tout le parc.
# L enregistrement n est donc exige que si -E est passe.

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-d <rep>] [-w <n>] [-c <n>] [-a <mode>] [-F <min>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -d  Répertoire du cache (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -a  Mode dont l'enregistrement doit être actif : ALWAYS, ON_DEMAND, ou TOUS (défaut: ${MODE_DEFAUT})"
    echo "  -w  Nombre d'écarts -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Nombre d'écarts -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -F  Âge max de l'instantané en minutes (défaut: ${FRAICHEUR_DEFAUT})"
    echo "  -E  Exiger un enregistrement actif : sans cette option la sonde relève la"
    echo "      configuration sans jamais alerter (l enregistrement est optionnel)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Écart : compte dont le mode correspond à -a mais dont le statut est DISABLED."
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Aucun écart entre mode attendu et statut réel"
    echo "  1 = WARNING  Écarts au-dessus du seuil -w"
    echo "  2 = CRITICAL Écarts au-dessus du seuil -c"
    echo "  3 = UNKNOWN  Instantané absent, périmé, ou collecté sans le mode étendu"
    exit 0
}

fichier_conf="$CONF_DEFAUT"
organisation=""
rep_cache="$REP_CACHE_DEFAUT"
fraicheur_max="$FRAICHEUR_DEFAUT"
seuil_warning="$SEUIL_W_DEFAUT"
seuil_critical="$SEUIL_C_DEFAUT"
mode_attendu="$MODE_DEFAUT"
exiger=0

while getopts "Eo:C:d:w:c:a:F:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        d) rep_cache="${OPTARG%/}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        a) mode_attendu="$OPTARG" ;;
        E) exiger=1 ;;
        F) fraicheur_max="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - la commande jq est requise mais absente sur ce poller"
    exit $STATE_UNKNOWN
fi

# L'organisation peut venir du fichier de credentials plutôt que de la ligne de commande
if [[ -z "$organisation" && -r "$fichier_conf" ]]; then
    # shellcheck source=/dev/null
    source "$fichier_conf" 2>/dev/null
    organisation="${SEWAN_ORGANISATION_ID:-}"
fi
if [[ -z "$organisation" ]]; then
    echo "UNKNOWN - Organisation Sewan non précisée (-o ou SEWAN_ORGANISATION_ID)"
    exit $STATE_UNKNOWN
fi

fichier_cache="${rep_cache}/${organisation}.json"
if [[ ! -r "$fichier_cache" ]]; then
    echo "UNKNOWN - Instantané absent : ${fichier_cache} — lancer collecte_sewan_endpoints.sh -o ${organisation}"
    exit $STATE_UNKNOWN
fi
if ! jq -e '.collecte.epoch' "$fichier_cache" &>/dev/null; then
    echo "UNKNOWN - Instantané illisible ou incomplet : ${fichier_cache}"
    exit $STATE_UNKNOWN
fi

epoch_collecte=$(jq -r '.collecte.epoch' "$fichier_cache")
age_min=$(( ( $(date +%s) - epoch_collecte ) / 60 ))
if (( age_min > fraicheur_max )); then
    echo "UNKNOWN - Instantané périmé : ${age_min} min (max ${fraicheur_max}) — le collecteur ne tourne plus ?"
    exit $STATE_UNKNOWN
fi

etendue=$(jq -r '.collecte.etendue // false' "$fichier_cache")
if [[ "$etendue" != "true" ]]; then
    echo "UNKNOWN - Instantané collecté sans le mode étendu — relancer collecte_sewan_endpoints.sh -A"
    exit $STATE_UNKNOWN
fi

compteurs=$(jq -r --arg attendu "$mode_attendu" '
    [ .comptes[] | select(.isActive != false) | select(.detail.enregistrement != null) ] as $examines
    | [ $examines[] | select(.detail.enregistrement.recordingStatus == "ENABLED") ] as $actifs
    | [ $examines[]
        | select($attendu == "TOUS" or .detail.enregistrement.recordingMode == $attendu)
        | select(.detail.enregistrement.recordingStatus != "ENABLED") ] as $ecarts
    | [ ($examines | length), ($actifs | length), ($ecarts | length) ] | map(if . == null then "" else tostring end) | join("\u001f")' "$fichier_cache" 2>/dev/null)
# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
IFS=$'\x1f' read -r nb_examines nb_actifs nb_ecarts <<< "$compteurs"
for v in nb_examines nb_actifs nb_ecarts; do
    [[ "${!v}" =~ ^[0-9]+$ ]] || printf -v "$v" '%s' 0
done

if (( nb_examines == 0 )); then
    echo "UNKNOWN - Aucun réglage d'enregistrement dans l'instantané"
    exit $STATE_UNKNOWN
fi

repartition=$(jq -r '
    [ .comptes[] | select(.isActive != false) | .detail.enregistrement | select(. != null)
      | "\(.recordingMode)/\(.recordingStatus)" ]
    | group_by(.) | map("\(.[0]):\(length)") | join(" ")' "$fichier_cache" 2>/dev/null)

perf="'comptes_examines'=${nb_examines};;;0 'enregistrements_actifs'=${nb_actifs};;;0 'ecarts'=${nb_ecarts};${seuil_warning};${seuil_critical};0"

if (( exiger == 0 )); then
    if (( nb_actifs == 0 )); then
        echo "OK - Enregistrement des appels inactif sur les ${nb_examines} compte(s) examiné(s) -> ${repartition} | ${perf}"
    else
        echo "OK - ${nb_actifs}/${nb_examines} enregistrement(s) actif(s) -> ${repartition} | ${perf}"
    fi
    exit $STATE_OK
fi

if (( nb_ecarts == 0 )); then
    echo "OK - ${nb_actifs}/${nb_examines} enregistrement(s) actif(s) -> ${repartition} | ${perf}"
    exit $STATE_OK
fi

detail=$(jq -r --arg attendu "$mode_attendu" --argjson max "$MAX_DETAIL" '
    [ .comptes[]
      | select(.isActive != false)
      | select(.detail.enregistrement != null)
      | select($attendu == "TOUS" or .detail.enregistrement.recordingMode == $attendu)
      | select(.detail.enregistrement.recordingStatus != "ENABLED")
      | "\(.voipLogin // .id)@\(.siteName // "site inconnu")(\(.detail.enregistrement.recordingMode))" ]
    | (.[0:$max] | join(" / ")) as $liste
    | if length > $max then "\($liste) / (+\(length - $max) autres)" else $liste end' \
    "$fichier_cache" 2>/dev/null)

if (( nb_ecarts >= seuil_critical )); then
    echo "CRITICAL - ${nb_ecarts} compte(s) en mode ${mode_attendu} sans enregistrement actif alors qu il est exigé -> ${detail} | ${perf}"
    exit $STATE_CRITICAL
elif (( nb_ecarts >= seuil_warning )); then
    echo "WARNING - ${nb_ecarts} compte(s) en mode ${mode_attendu} sans enregistrement actif alors qu il est exigé -> ${detail} | ${perf}"
    exit $STATE_WARNING
else
    echo "OK - ${nb_actifs}/${nb_examines} enregistrement(s) actif(s), ${nb_ecarts} écart(s) sous le seuil -> ${repartition} | ${perf}"
    exit $STATE_OK
fi
