#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_appels.sh
# Description : Volumétrie des appels Sewan sur la fenêtre agrégée par
#               collecte_sewan_appels.sh : entrants, sortants, internes, total
#               et débit par minute. Le compte d'API n'ayant pas d'identité,
#               les journaux d'appels ne se lisent que compte par compte : la
#               sonde lit l'instantané du collecteur au lieu de refaire cette
#               collecte à chaque contrôle. Informative par défaut ; -l et -L
#               alertent sur un silence anormal (plus aucun appel alors que
#               l'activité est attendue), coupure que les sondes d'état ne
#               voient pas toujours.
# Date        : 2026-08-31
# Version     : 2.0
# Usage       : ./check_sewan_appels.sh [-d <rep>] [-l <n>] [-L <n>] [-F <min>] [-O <HH:MM-HH:MM>] [-J <jours>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Volumétrie de la fenêtre collectée :
#   ./check_sewan_appels.sh
#
#   Alerte sous 5 appels sur la fenêtre, critique sans aucun appel :
#   ./check_sewan_appels.sh -l 5 -L 1
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_appels.sh -l $ARG1$ -L $ARG2$
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly FRAICHEUR_DEFAUT=30
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3
readonly PLAGE_DEFAUT="08:00-20:00"
readonly JOURS_DEFAUT="1-6"

afficher_aide() {
    echo "Usage : $(basename "$0") [-d <rep>] [-l <n>] [-L <n>] [-F <min>] [-O <HH:MM-HH:MM>] [-J <jours>]"
    echo ""
    echo "  -d  Répertoire du cache (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -l  Total d'appels sous lequel remonter WARNING (désactivé par défaut)"
    echo "  -L  Total d'appels sous lequel remonter CRITICAL (désactivé par défaut)"
    echo "  -F  Âge max de l'instantané en minutes (défaut: ${FRAICHEUR_DEFAUT})"
    echo "  -O  Plage d'activité HH:MM-HH:MM, heure locale du poller (défaut: ${PLAGE_DEFAUT})"
    echo "  -J  Jours d'activité, 1 = lundi … 7 = dimanche, ex. 1-6 ou 1-5,7 (défaut: ${JOURS_DEFAUT})"
    echo "      Hors plage, WARNING et CRITICAL sont ramenés à OK ; -O 00:00-24:00 surveille en continu"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Volumétrie relevée (aucun seuil franchi)"
    echo "  1 = WARNING  Total d'appels sous le seuil -l"
    echo "  2 = CRITICAL Total d'appels sous le seuil -L"
    echo "  3 = UNKNOWN  Instantané absent, périmé ou illisible"
    exit 0
}

rep_cache="$REP_CACHE_DEFAUT"
fraicheur_max="$FRAICHEUR_DEFAUT"
seuil_bas_warning=""
seuil_bas_critical=""

plage_activite="$PLAGE_DEFAUT"
jours_activite="$JOURS_DEFAUT"

while getopts "O:J:d:l:L:F:h" opt; do
    case $opt in
        d) rep_cache="${OPTARG%/}" ;;
        l) seuil_bas_warning="$OPTARG" ;;
        L) seuil_bas_critical="$OPTARG" ;;
        F) fraicheur_max="$OPTARG" ;;
        O) plage_activite="$OPTARG" ;;
        J) jours_activite="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Plage d'activité ───────────────────────────────────────────────────────
# Magasins fermés et agents déconnectés font monter les taux d'appels perdus et
# vident les groupes d'appels sans qu'il y ait de panne : hors plage, un
# dépassement n'est pas une alerte.
if [[ ! "$plage_activite" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]-(([01][0-9]|2[0-3]):[0-5][0-9]|24:00)$ ]]; then
    echo "UNKNOWN - Plage d'activité invalide (-O) : ${plage_activite}"
    exit $STATE_UNKNOWN
fi
if [[ ! "$jours_activite" =~ ^[1-7](-[1-7])?(,[1-7](-[1-7])?)*$ ]]; then
    echo "UNKNOWN - Jours d'activité invalides (-J) : ${jours_activite}"
    exit $STATE_UNKNOWN
fi
debut_plage="${plage_activite%-*}"
fin_plage="${plage_activite#*-}"
debut_plage=$(( 10#${debut_plage%:*} * 60 + 10#${debut_plage#*:} ))
fin_plage=$(( 10#${fin_plage%:*} * 60 + 10#${fin_plage#*:} ))
jours_retenus=""
IFS=',' read -r -a morceaux_jours <<< "$jours_activite"
for morceau in "${morceaux_jours[@]}"; do
    if (( ${morceau%-*} > ${morceau#*-} )); then
        echo "UNKNOWN - Jours d'activité invalides (-J) : ${morceau} est à l'envers"
        exit $STATE_UNKNOWN
    fi
    for (( jour = ${morceau%-*}; jour <= ${morceau#*-}; jour++ )); do
        jours_retenus+="$jour"
    done
done
read -r jour_courant heure_courante minute_courante <<< "$(date '+%u %H %M')"
minutes_courantes=$(( 10#$heure_courante * 60 + 10#$minute_courante ))
hors_plage=1
if [[ "$jours_retenus" == *"$jour_courant"* ]]; then
    if (( debut_plage <= fin_plage )); then
        (( minutes_courantes >= debut_plage && minutes_courantes < fin_plage )) && hors_plage=0
    else
        (( minutes_courantes >= debut_plage || minutes_courantes < fin_plage )) && hors_plage=0
    fi
fi

# Termine sur une alerte ; hors plage d'activité elle devient OK, message et perfdata conservés
alerter() {
    local etat="$1" message="$2" libelle="WARNING"
    (( etat == STATE_CRITICAL )) && libelle="CRITICAL"
    if (( hors_plage == 1 )); then
        echo "OK - Hors plage d'activité (${plage_activite}, jours ${jours_activite}), ${libelle} non retenu : ${message}"
        exit $STATE_OK
    fi
    echo "${libelle} - ${message}"
    exit "$etat"
}

if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - la commande jq est requise mais absente sur ce poller"
    exit $STATE_UNKNOWN
fi

fichier_cache="${rep_cache}/appels.json"
if [[ ! -r "$fichier_cache" ]]; then
    echo "UNKNOWN - Instantané absent : ${fichier_cache} — lancer collecte_sewan_appels.sh"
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

fenetre=$(jq -r '.collecte.fenetre_min // 0' "$fichier_cache")
[[ "$fenetre" =~ ^[0-9]+$ ]] || fenetre=0

read -r nb_total nb_entrants nb_sortants nb_internes identites_ko < <(jq -r '
    [ (.totaux.total // 0), (.totaux.entrants // 0), (.totaux.sortants // 0),
      (.totaux.internes // 0), (.collecte.identites_en_erreur // 0) ] | map(tostring) | join(" ")' "$fichier_cache")
for v in nb_total nb_entrants nb_sortants nb_internes identites_ko; do
    [[ "${!v}" =~ ^[0-9]+$ ]] || printf -v "$v" '%s' 0
done

debit=$(awk -v n="$nb_total" -v m="$fenetre" 'BEGIN { printf "%.2f", (m > 0 ? n / m : 0) }')
perf="'appels_total'=${nb_total};;;0 'entrants'=${nb_entrants};;;0 'sortants'=${nb_sortants};;;0 'internes'=${nb_internes};;;0 'appels_par_minute'=${debit};;;0"
resume="${nb_total} appel(s) sur ${fenetre} min (${nb_entrants} entrant(s), ${nb_sortants} sortant(s), ${nb_internes} interne(s), ${debit}/min)"
(( identites_ko > 0 )) && resume+=" [${identites_ko} compte(s) non collecté(s)]"

if [[ "$seuil_bas_critical" =~ ^[0-9]+$ ]] && (( nb_total < seuil_bas_critical )); then
    alerter "$STATE_CRITICAL" "Activité téléphonique quasi nulle : ${resume} (plancher ${seuil_bas_critical}) | ${perf}"
elif [[ "$seuil_bas_warning" =~ ^[0-9]+$ ]] && (( nb_total < seuil_bas_warning )); then
    alerter "$STATE_WARNING" "Activité téléphonique faible : ${resume} (plancher ${seuil_bas_warning}) | ${perf}"
fi
echo "OK - ${resume} | ${perf}"
exit $STATE_OK
