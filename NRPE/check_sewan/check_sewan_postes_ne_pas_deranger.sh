#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_postes_ne_pas_deranger.sh
# Description : Postes laissés en « ne pas déranger » dans le parc Sewan, lus dans
#               l'instantané du collecteur en mode étendu (-A). Un poste en DND
#               est enregistré, joignable, et ne sonne pas : aucune sonde
#               d'état ne le voit, et l'utilisateur s'en aperçoit rarement le
#               jour même. Sonde de veille, à seuil volontairement large — le
#               DND est une fonction normale, c'est son accumulation qui
#               signale un oubli.
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_sewan_postes_ne_pas_deranger.sh [-o <organizationId>] [-d <rep>] [-w <n>] [-c <n>] [-P] [-F <min>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Postes en ne pas déranger de l'organisation par défaut :
#   ./check_sewan_postes_ne_pas_deranger.sh
#
#   Seuils exprimés en pourcentage du parc actif :
#   ./check_sewan_postes_ne_pas_deranger.sh -P -w 5 -c 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Nécessite collecte_sewan_endpoints.sh -A dans la crontab.
#   Commande Centreon :
#   $USER1$/check_sewan_postes_ne_pas_deranger.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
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
readonly SEUIL_W_DEFAUT=10
readonly SEUIL_C_DEFAUT=30

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-d <rep>] [-w <n>] [-c <n>] [-P] [-F <min>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -d  Répertoire du cache (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -w  Nombre (ou % avec -P) de postes en DND -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Nombre (ou % avec -P) de postes en DND -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -P  Interpréter -w et -c en pourcentage du parc actif"
    echo "  -F  Âge max de l'instantané en minutes (défaut: ${FRAICHEUR_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Nombre de postes en DND sous le seuil -w"
    echo "  1 = WARNING  Nombre de postes en DND au-dessus du seuil -w"
    echo "  2 = CRITICAL Nombre de postes en DND au-dessus du seuil -c"
    echo "  3 = UNKNOWN  Instantané absent, périmé, ou collecté sans le mode étendu"
    exit 0
}

fichier_conf="$CONF_DEFAUT"
organisation=""
rep_cache="$REP_CACHE_DEFAUT"
fraicheur_max="$FRAICHEUR_DEFAUT"
seuil_warning="$SEUIL_W_DEFAUT"
seuil_critical="$SEUIL_C_DEFAUT"
en_pourcent=0

while getopts "o:C:d:w:c:F:Ph" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        d) rep_cache="${OPTARG%/}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        F) fraicheur_max="$OPTARG" ;;
        P) en_pourcent=1 ;;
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

# jq compte, bash ne parcourt que la liste plafonnée des postes concernés :
# sur un parc de plusieurs milliers de comptes, une boucle shell complète serait
# du temps perdu à chaque check.
compteurs=$(jq -r '
    [ .comptes[] | select(.isActive != false) | select(.detail.ne_pas_deranger != null) ] as $examines
    | [ $examines[] | select(.detail.ne_pas_deranger.isEnabled == true) ] as $dnd
    | [ ($examines | length), ($dnd | length) ] | map(if . == null then "" else tostring end) | join("\u001f")' "$fichier_cache" 2>/dev/null)
# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
IFS=$'\x1f' read -r nb_examines nb_dnd <<< "$compteurs"
[[ "$nb_examines" =~ ^[0-9]+$ ]] || nb_examines=0
[[ "$nb_dnd" =~ ^[0-9]+$ ]] || nb_dnd=0

if (( nb_examines == 0 )); then
    echo "UNKNOWN - Aucun réglage « ne pas déranger » dans l'instantané"
    exit $STATE_UNKNOWN
fi

detail=""
if (( nb_dnd > 0 )); then
    detail=$(jq -r --argjson max "$MAX_DETAIL" '
        [ .comptes[]
          | select(.isActive != false)
          | select(.detail.ne_pas_deranger.isEnabled == true)
          | "\(.voipLogin // .id)@\(.siteName // "site inconnu")" ]
        | (.[0:$max] | join(" / ")) as $liste
        | if length > $max then "\($liste) / (+\(length - $max) autres)" else $liste end' \
        "$fichier_cache" 2>/dev/null)
fi

taux=$(awk -v n="$nb_dnd" -v t="$nb_examines" 'BEGIN { printf "%.1f", (t > 0 ? n * 100 / t : 0) }')

if (( en_pourcent == 1 )); then
    valeur_comparee="$taux"
    unite="%"
else
    valeur_comparee="$nb_dnd"
    unite=" poste(s)"
fi
depasse=$(awk -v v="$valeur_comparee" -v w="$seuil_warning" -v c="$seuil_critical" \
    'BEGIN { if (v >= c) print "c"; else if (v >= w) print "w"; else print "o" }')

perf="'comptes_actifs'=${nb_examines};;;0 'ne_pas_deranger'=${nb_dnd};;;0 'taux_dnd'=${taux}%;;;0;100"

case "$depasse" in
    c) echo "CRITICAL - ${nb_dnd}/${nb_examines} poste(s) en ne pas déranger (${taux}%, seuil ${seuil_critical}${unite}) -> ${detail} | ${perf}"
       exit $STATE_CRITICAL ;;
    w) echo "WARNING - ${nb_dnd}/${nb_examines} poste(s) en ne pas déranger (${taux}%, seuil ${seuil_warning}${unite}) -> ${detail} | ${perf}"
       exit $STATE_WARNING ;;
    *) echo "OK - ${nb_dnd}/${nb_examines} poste(s) en ne pas déranger (${taux}%) | ${perf}"
       exit $STATE_OK ;;
esac
