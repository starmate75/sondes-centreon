#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_collaboration_webex.sh
# Description : Licences Webex du parc Sewan, lues dans l'instantané du collecteur
#               lancé en mode étendu (-A). Aucun appel API.
#               Le seul écart facturable est la licence active sur un compte
#               désactivé : elle continue d'être payée pour personne.
#               isWebexAllowed est vrai sur la totalité du parc du client : c'est
#               l'éligibilité de l'offre, pas une autorisation accordée compte par
#               compte. Les comptes éligibles sans licence sont donc comptés, jamais
#               signalés — sans quoi la sonde dénoncerait les 43 comptes d'un parc
#               qui n'a simplement pas souscrit Webex.
# Date        : 2026-12-22
# Version     : 1.4
# Usage       : ./check_sewan_collaboration_webex.sh [-o <organizationId>] [-d <rep>] [-w <n>] [-c <n>] [-F <min>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   État des licences Webex de l'organisation par défaut :
#   ./check_sewan_collaboration_webex.sh
#
#   Alerte dès 3 écarts entre autorisation et licence :
#   ./check_sewan_collaboration_webex.sh -w 3 -c 10
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Nécessite collecte_sewan_endpoints.sh -A dans la crontab.
#   Commande Centreon :
#   $USER1$/check_sewan_collaboration_webex.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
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
readonly SEUIL_W_DEFAUT=3
readonly SEUIL_C_DEFAUT=10

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-d <rep>] [-w <n>] [-c <n>] [-F <min>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -d  Répertoire du cache (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -w  Nombre d'écarts -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Nombre d'écarts -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -F  Âge max de l'instantané en minutes (défaut: ${FRAICHEUR_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Écart : compte autorisé sans licence active, ou licence active sur un"
    echo "compte désactivé."
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Autorisations et licences cohérentes"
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

while getopts "o:C:d:w:c:F:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        d) rep_cache="${OPTARG%/}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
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

lignes=$(jq -r '
    .comptes[]
    | select(.detail.webex != null)
    | [ (.voipLogin // .id),
        (.siteName // "site inconnu"),
        (if .isActive == false then "0" else "1" end),
        (if .isWebexAllowed then "1" else "0" end),
        (if .detail.webex.isActive then "1" else "0" end),
        (.detail.webex.license // "") ]
    | map(if . == null then "" else tostring end) | join("\u001f")' "$fichier_cache" 2>/dev/null)

declare -A par_licence
nb_examines=0; nb_licences=0; nb_autorises=0
nb_sans_licence=0; nb_orphelines=0
detail=""; nb_aff=0

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r login site actif autorise licence_active licence; do
    [[ -z "$login" ]] && continue
    (( nb_examines++ ))
    [[ "$autorise" == "1" ]] && (( nb_autorises++ ))

    if [[ "$licence_active" == "1" ]]; then
        (( nb_licences++ ))
        [[ -n "$licence" ]] && par_licence["$licence"]=$(( ${par_licence["$licence"]:-0} + 1 ))
        # Une licence active sur un compte désactivé reste facturée
        if [[ "$actif" == "0" ]]; then
            (( nb_orphelines++ ))
            (( nb_aff < MAX_DETAIL )) && { detail+="${login}@${site} licence sur compte désactivé / "; (( nb_aff++ )); }
        fi
    elif [[ "$autorise" == "1" && "$actif" == "1" ]]; then
        # isWebexAllowed est vrai sur la totalite du parc : c est l eligibilite de
        # l offre, pas une autorisation accordee compte par compte. Compte, jamais alerte.
        (( nb_sans_licence++ ))
    fi
done <<< "$lignes"

if (( nb_examines == 0 )); then
    echo "UNKNOWN - Aucune information Webex dans l'instantané"
    exit $STATE_UNKNOWN
fi

nb_ecarts=$nb_orphelines
(( nb_ecarts > nb_aff )) && detail+="(+$(( nb_ecarts - nb_aff )) autres) / "

perf="'comptes_examines'=${nb_examines};;;0 'eligibles'=${nb_autorises};;;0 'licences_actives'=${nb_licences};;;0 'eligibles_sans_licence'=${nb_sans_licence};;;0 'licences_orphelines'=${nb_orphelines};;;0 'ecarts'=${nb_ecarts};${seuil_warning};${seuil_critical};0"
repartition=""
for cle in "${!par_licence[@]}"; do
    perf+=" 'licence_${cle}'=${par_licence[$cle]};;;0"
    repartition+="${cle}:${par_licence[$cle]} "
done

if (( nb_ecarts >= seuil_critical )); then
    echo "CRITICAL - ${nb_orphelines} licence(s) Webex active(s) sur un compte désactivé, facturée(s) pour rien -> ${detail% / } | ${perf}"
    exit $STATE_CRITICAL
elif (( nb_ecarts >= seuil_warning )); then
    echo "WARNING - ${nb_orphelines} licence(s) Webex active(s) sur un compte désactivé, facturée(s) pour rien -> ${detail% / } | ${perf}"
    exit $STATE_WARNING
else
    if (( nb_licences == 0 )); then
        echo "OK - Webex non utilisé : aucune licence active sur ${nb_examines} compte(s) éligible(s) | ${perf}"
    else
        echo "OK - ${nb_licences} licence(s) Webex active(s) sur ${nb_examines} compte(s) éligible(s) -> ${repartition}| ${perf}"
    fi
    exit $STATE_OK
fi
