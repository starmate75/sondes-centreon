#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_appels_qualite_mos.sh
# Description : Qualité audio perçue des appels Sewan, à partir du score MOS
#               présent dans les CDR agrégés par collecte_sewan_appels.sh.
#               Contrairement aux sondes d'état, elle voit la dégradation qui ne
#               coupe rien : trunk enregistré, appels aboutis, mais voix hachée
#               par de la gigue ou de la perte. Le verdict porte sur le MOS moyen
#               de la fenêtre et sur la part d'appels passés sous le seuil
#               d'acceptabilité.
# Date        : 2026-08-31
# Version     : 1.0
# Usage       : ./check_sewan_appels_qualite_mos.sh [-d <rep>] [-w <mos>] [-c <mos>] [-p <taux>] [-F <min>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Qualité audio sur la fenêtre collectée :
#   ./check_sewan_appels_qualite_mos.sh
#
#   Exigence relevée : moyenne sous 4.0 en WARNING, sous 3.6 en CRITICAL :
#   ./check_sewan_appels_qualite_mos.sh -w 4.0 -c 3.6
#
#   Alerte aussi si plus de 10 % des appels passent sous le seuil :
#   ./check_sewan_appels_qualite_mos.sh -p 10
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_appels_qualite_mos.sh -w $ARG1$ -c $ARG2$
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly FRAICHEUR_DEFAUT=30
# Échelle ITU-T P.800 : au-dessous de 3.6 la gêne devient perceptible,
# au-dessous de 3.1 la conversation est pénible.
readonly SEUIL_W_DEFAUT=3.6
readonly SEUIL_C_DEFAUT=3.1
readonly MINIMUM_DEFAUT=5
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

afficher_aide() {
    echo "Usage : $(basename "$0") [-d <rep>] [-w <mos>] [-c <mos>] [-p <taux>] [-F <min>]"
    echo ""
    echo "  -d  Répertoire du cache (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -w  MOS moyen sous lequel remonter WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  MOS moyen sous lequel remonter CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -p  Part en % d'appels sous le seuil -w déclenchant un WARNING (désactivé par défaut)"
    echo "  -M  Nombre de mesures MOS minimum pour rendre un verdict (défaut: ${MINIMUM_DEFAUT})"
    echo "  -F  Âge max de l'instantané en minutes (défaut: ${FRAICHEUR_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       MOS moyen au-dessus du seuil -w"
    echo "  1 = WARNING  MOS moyen sous le seuil -w, ou trop d'appels dégradés (-p)"
    echo "  2 = CRITICAL MOS moyen sous le seuil -c"
    echo "  3 = UNKNOWN  Instantané absent, périmé, illisible, ou aucune mesure MOS"
    exit 0
}

rep_cache="$REP_CACHE_DEFAUT"
fraicheur_max="$FRAICHEUR_DEFAUT"
seuil_warning="$SEUIL_W_DEFAUT"
seuil_critical="$SEUIL_C_DEFAUT"
seuil_part=""
minimum_mesures="$MINIMUM_DEFAUT"

while getopts "d:w:c:p:M:F:h" opt; do
    case $opt in
        d) rep_cache="${OPTARG%/}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        p) seuil_part="$OPTARG" ;;
        M) minimum_mesures="$OPTARG" ;;
        F) fraicheur_max="$OPTARG" ;;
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
nb_mesures=$(jq -r '.mos.mesures // 0' "$fichier_cache")
[[ "$nb_mesures" =~ ^[0-9]+$ ]] || nb_mesures=0

if (( nb_mesures < minimum_mesures )); then
    # Le MOS n'est pas renseigné sur tous les CDR : sans assez de mesures, une
    # moyenne sur deux appels ne dit rien de la qualité de la plateforme.
    echo "OK - Trop peu de mesures MOS pour un verdict (${nb_mesures} sur ${fenetre} min) | 'mos_mesures'=${nb_mesures};;;0"
    exit $STATE_OK
fi

mos_moyen=$(jq -r '.mos.moyenne // 0' "$fichier_cache")
mos_min=$(jq -r '.mos.minimum // 0' "$fichier_cache")
nb_degrades=$(jq -r '.mos.sous_seuil // 0' "$fichier_cache")
[[ "$nb_degrades" =~ ^[0-9]+$ ]] || nb_degrades=0

mos_moyen=$(printf '%.2f' "$mos_moyen" 2>/dev/null) || mos_moyen=0
mos_min=$(printf '%.2f' "$mos_min" 2>/dev/null) || mos_min=0
part_degradee=$(awk -v n="$nb_degrades" -v t="$nb_mesures" 'BEGIN { printf "%.1f", (t > 0 ? n * 100 / t : 0) }')

perf="'mos_moyen'=${mos_moyen};${seuil_warning};${seuil_critical};1;5 'mos_minimum'=${mos_min};;;1;5 'mos_mesures'=${nb_mesures};;;0 'appels_degrades'=${nb_degrades};;;0 'part_degradee'=${part_degradee}%;;;0;100"
resume="MOS moyen ${mos_moyen} sur ${nb_mesures} mesure(s) en ${fenetre} min (minimum ${mos_min}, ${nb_degrades} appel(s) dégradé(s) soit ${part_degradee}%)"

verdict=$(awk -v m="$mos_moyen" -v w="$seuil_warning" -v c="$seuil_critical" \
    'BEGIN { if (m <= c) print "c"; else if (m <= w) print "w"; else print "o" }')

if [[ "$verdict" == "c" ]]; then
    echo "CRITICAL - Qualité audio dégradée : ${resume} (plancher ${seuil_critical}) | ${perf}"
    exit $STATE_CRITICAL
elif [[ "$verdict" == "w" ]]; then
    echo "WARNING - Qualité audio en baisse : ${resume} (seuil ${seuil_warning}) | ${perf}"
    exit $STATE_WARNING
fi

if [[ -n "$seuil_part" ]]; then
    part_depassee=$(awk -v p="$part_degradee" -v s="$seuil_part" 'BEGIN { print (p >= s) ? 1 : 0 }')
    if [[ "$part_depassee" == "1" ]]; then
        echo "WARNING - ${part_degradee}% des appels sous MOS ${seuil_warning} (seuil ${seuil_part}%) : ${resume} | ${perf}"
        exit $STATE_WARNING
    fi
fi

echo "OK - ${resume} | ${perf}"
exit $STATE_OK
