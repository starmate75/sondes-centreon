#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_appels_manques.sh
# Description : Taux d'appels entrants restés sans réponse (statut MISSED) sur la
#               fenêtre agrégée par collecte_sewan_appels.sh. Indicateur de
#               joignabilité : un taux qui décroche traduit un standard
#               débordé, un groupe d'appels vide d'agents ou un renvoi perdu.
#               Le taux n'est calculé qu'au-delà d'un volume minimum.
# Date        : 2026-08-31
# Version     : 1.2
# Usage       : ./check_sewan_appels_manques.sh [-d <rep>] [-w <taux>] [-c <taux>] [-n] [-F <min>] [-O <HH:MM-HH:MM>] [-J <jours>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Taux d'appels manqués sur la fenêtre collectée :
#   ./check_sewan_appels_manques.sh
#
#   Alerte au-delà de 30 appels manqués en valeur absolue :
#   ./check_sewan_appels_manques.sh -n -w 30 -c 60
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_appels_manques.sh -w $ARG1$ -c $ARG2$
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly FRAICHEUR_DEFAUT=30
readonly SEUIL_W_DEFAUT=25
readonly SEUIL_C_DEFAUT=50
readonly MINIMUM_DEFAUT=10
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3
readonly PLAGE_DEFAUT="08:00-20:00"
readonly JOURS_DEFAUT="1-6"

afficher_aide() {
    echo "Usage : $(basename "$0") [-d <rep>] [-w <taux>] [-c <taux>] [-n] [-F <min>]"
    echo ""
    echo "  -d  Répertoire du cache (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -w  Taux en % appel(s) manqué(s) -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Taux en % appel(s) manqué(s) -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -n  Interpréter -w et -c comme un nombre d'appels et non un taux"
    echo "  -M  Nombre d'appels minimum pour qu'un taux soit calculé (défaut: ${MINIMUM_DEFAUT})"
    echo "  -F  Âge max de l'instantané en minutes (défaut: ${FRAICHEUR_DEFAUT})"
    echo "  -O  Plage d'activité HH:MM-HH:MM, heure locale du poller (défaut: ${PLAGE_DEFAUT})"
    echo "  -J  Jours d'activité, 1 = lundi … 7 = dimanche, ex. 1-6 ou 1-5,7 (défaut: ${JOURS_DEFAUT})"
    echo "      Hors plage, WARNING et CRITICAL sont ramenés à OK ; -O 00:00-24:00 surveille en continu"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Statuts comptabilisés : MISSED"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Taux sous le seuil -w"
    echo "  1 = WARNING  Taux au-dessus du seuil -w"
    echo "  2 = CRITICAL Taux au-dessus du seuil -c"
    echo "  3 = UNKNOWN  Instantané absent, périmé ou illisible"
    exit 0
}

rep_cache="$REP_CACHE_DEFAUT"
fraicheur_max="$FRAICHEUR_DEFAUT"
seuil_warning="$SEUIL_W_DEFAUT"
seuil_critical="$SEUIL_C_DEFAUT"
en_nombre=0
minimum_significatif="$MINIMUM_DEFAUT"

plage_activite="$PLAGE_DEFAUT"
jours_activite="$JOURS_DEFAUT"

while getopts "O:J:d:w:c:F:M:nh" opt; do
    case $opt in
        d) rep_cache="${OPTARG%/}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        F) fraicheur_max="$OPTARG" ;;
        n) en_nombre=1 ;;
        M) minimum_significatif="$OPTARG" ;;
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
tronque=$(jq -r '.collecte.tronque // false' "$fichier_cache")
total=$(jq -r '.totaux.total // 0' "$fichier_cache")
[[ "$total" =~ ^[0-9]+$ ]] || total=0

# MISSED n existe que sur une jambe entrante : rapporter ces appels au total dilue le
# taux avec les sortants et les internes. Un magasin dont la moitie des appels entrants
# reste sans reponse ressortait a 12 % au lieu de 50 %, sous le seuil WARNING.
nb_concerne=$(jq -r '.statuts_par_sens.entrants.MISSED // .statuts.MISSED // 0' "$fichier_cache")
[[ "$nb_concerne" =~ ^[0-9]+$ ]] || nb_concerne=0
nb_entrants=$(jq -r '.totaux.entrants // 0' "$fichier_cache")
[[ "$nb_entrants" =~ ^[0-9]+$ ]] || nb_entrants=0
attente=$(jq -r '.totaux.attente_moyenne // 0' "$fichier_cache")
attente_arrondie=$(printf '%.0f' "$attente" 2>/dev/null) || attente_arrondie=0
detail=" -> ${nb_entrants} appel(s) entrant(s), attente moyenne ${attente_arrondie}s"

base=$nb_entrants
(( base == 0 )) && base=$total
taux=$(awk -v n="$nb_concerne" -v t="$base" 'BEGIN { printf "%.1f", (t > 0 ? n * 100 / t : 0) }')
perf="'appels_manques'=${nb_concerne};;;0 'appels_entrants'=${nb_entrants};;;0 'appels_total'=${total};;;0 'attente_moyenne'=${attente_arrondie}s;;;0 'taux_manques'=${taux}%;${seuil_warning};${seuil_critical};0;100"

# Sur une fenêtre presque vide, un taux n'a aucun sens statistique : deux appels
# dont un rejeté donneraient 50 % et une alerte permanente la nuit.
if (( total < minimum_significatif )); then
    echo "OK - Activité trop faible pour un taux (appel(s) entrant(s) manqué(s) : ${nb_concerne}/${nb_entrants} entrant(s) sur ${fenetre} min) | ${perf}"
    exit $STATE_OK
fi

if (( en_nombre == 1 )); then
    valeur_comparee="$nb_concerne"
    unite="appel(s)"
else
    valeur_comparee="$taux"
    unite="%"
fi
depasse=$(awk -v v="$valeur_comparee" -v w="$seuil_warning" -v c="$seuil_critical" \
    'BEGIN { if (v >= c) print "c"; else if (v >= w) print "w"; else print "o" }')

mention_tronque=""
[[ "$tronque" == "true" ]] && mention_tronque=" [agrégats partiels : plafond de pages atteint]"

case "$depasse" in
    c) alerter "$STATE_CRITICAL" "${nb_concerne}/${nb_entrants} appel(s) entrant(s) manqué(s) sur ${fenetre} min (${taux}%, seuil ${seuil_critical}${unite})${detail}${mention_tronque} | ${perf}" ;;
    w) alerter "$STATE_WARNING" "${nb_concerne}/${nb_entrants} appel(s) entrant(s) manqué(s) sur ${fenetre} min (${taux}%, seuil ${seuil_warning}${unite})${detail}${mention_tronque} | ${perf}" ;;
    *) echo "OK - ${nb_concerne}/${nb_entrants} appel(s) entrant(s) manqué(s) sur ${fenetre} min (${taux}%)${detail}${mention_tronque} | ${perf}"
       exit $STATE_OK ;;
esac
