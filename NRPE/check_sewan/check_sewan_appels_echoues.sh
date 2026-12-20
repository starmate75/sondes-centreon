#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_appels_echoues.sh
# Description : Taux d'appels échoués sur la fenêtre agrégée par
#               collecte_sewan_appels.sh : REJECTED, BUSY et USER_NOT_FOUND.
#               Un taux qui grimpe signale une route entrante cassée, un
#               numéro non provisionné ou un trunk saturé bien avant que les
#               utilisateurs ne remontent l'incident. Le taux n'est calculé
#               qu'au-delà d'un volume minimum, faute de quoi une nuit calme
#               déclencherait une alerte permanente.
# Date        : 2026-08-31
# Version     : 1.0
# Usage       : ./check_sewan_appels_echoues.sh [-d <rep>] [-w <taux>] [-c <taux>] [-n] [-F <min>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Taux d'échec sur la fenêtre collectée :
#   ./check_sewan_appels_echoues.sh
#
#   Seuils resserrés, calcul dès 20 appels :
#   ./check_sewan_appels_echoues.sh -w 5 -c 15 -M 20
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_appels_echoues.sh -w $ARG1$ -c $ARG2$
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly FRAICHEUR_DEFAUT=30
readonly SEUIL_W_DEFAUT=10
readonly SEUIL_C_DEFAUT=25
readonly MINIMUM_DEFAUT=10
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

afficher_aide() {
    echo "Usage : $(basename "$0") [-d <rep>] [-w <taux>] [-c <taux>] [-n] [-F <min>]"
    echo ""
    echo "  -d  Répertoire du cache (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -w  Taux en % appel(s) échoué(s) -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Taux en % appel(s) échoué(s) -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -n  Interpréter -w et -c comme un nombre d'appels et non un taux"
    echo "  -M  Nombre d'appels minimum pour qu'un taux soit calculé (défaut: ${MINIMUM_DEFAUT})"
    echo "  -F  Âge max de l'instantané en minutes (défaut: ${FRAICHEUR_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Statuts comptabilisés : REJECTED, BUSY, USER_NOT_FOUND"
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

while getopts "d:w:c:F:M:nh" opt; do
    case $opt in
        d) rep_cache="${OPTARG%/}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        F) fraicheur_max="$OPTARG" ;;
        n) en_nombre=1 ;;
        M) minimum_significatif="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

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

nb_rejetes=$(jq -r '.statuts.REJECTED // 0' "$fichier_cache")
nb_occupes=$(jq -r '.statuts.BUSY // 0' "$fichier_cache")
nb_inconnus=$(jq -r '.statuts.USER_NOT_FOUND // 0' "$fichier_cache")
for v in nb_rejetes nb_occupes nb_inconnus; do
    [[ "${!v}" =~ ^[0-9]+$ ]] || printf -v "$v" '%s' 0
done
nb_concerne=$(( nb_rejetes + nb_occupes + nb_inconnus ))
detail=" -> ${nb_rejetes} rejeté(s), ${nb_occupes} occupé(s), ${nb_inconnus} destinataire(s) inconnu(s)"

taux=$(awk -v n="$nb_concerne" -v t="$total" 'BEGIN { printf "%.1f", (t > 0 ? n * 100 / t : 0) }')
perf="'appels_echoues'=${nb_concerne};;;0 'rejetes'=${nb_rejetes};;;0 'occupes'=${nb_occupes};;;0 'destinataires_inconnus'=${nb_inconnus};;;0 'appels_total'=${total};;;0 'taux_echec'=${taux}%;${seuil_warning};${seuil_critical};0;100"

# Sur une fenêtre presque vide, un taux n'a aucun sens statistique : deux appels
# dont un rejeté donneraient 50 % et une alerte permanente la nuit.
if (( total < minimum_significatif )); then
    echo "OK - Activité trop faible pour un taux (appel(s) échoué(s) : ${nb_concerne}/${total} appel(s) sur ${fenetre} min) | ${perf}"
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
    c) echo "CRITICAL - ${nb_concerne}/${total} appel(s) échoué(s) sur ${fenetre} min (${taux}%, seuil ${seuil_critical}${unite})${detail}${mention_tronque} | ${perf}"
       exit $STATE_CRITICAL ;;
    w) echo "WARNING - ${nb_concerne}/${total} appel(s) échoué(s) sur ${fenetre} min (${taux}%, seuil ${seuil_warning}${unite})${detail}${mention_tronque} | ${perf}"
       exit $STATE_WARNING ;;
    *) echo "OK - ${nb_concerne}/${total} appel(s) échoué(s) sur ${fenetre} min (${taux}%)${detail}${mention_tronque} | ${perf}"
       exit $STATE_OK ;;
esac
