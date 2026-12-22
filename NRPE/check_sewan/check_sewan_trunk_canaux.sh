#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_trunk_canaux.sh
# Description : Saturation des canaux des trunks SIP Sewan, à partir de
#               l'instantané de collecte_sewan_canaux.sh. Le pic d'occupation
#               est RECONSTRUIT par recouvrement des CDR sur la fenêtre écoulée :
#               ce n'est pas une mesure temps réel — l'API n'en expose aucune —
#               mais un maximum a posteriori. Un trunk qui a atteint sa capacité
#               a refusé des appels sans qu'aucun compteur ne le dise.
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_sewan_trunk_canaux.sh [-d <rep>] [-w <taux>] [-c <taux>] [-n <trunk>] [-M <n>] [-F <min>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tous les trunks, alerte à 75% et 90% d'occupation :
#   ./check_sewan_trunk_canaux.sh
#
#   Un trunk précis, seuils resserrés :
#   ./check_sewan_trunk_canaux.sh -n "Trunk Siege" -w 60 -c 80
#
#   Parc où les trunks sont volontairement dimensionnés au plus juste :
#   ./check_sewan_trunk_canaux.sh -w 90 -c 100
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_trunk_canaux.sh -w $ARG1$ -c $ARG2$
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly FRAICHEUR_DEFAUT=90
readonly SEUIL_W_DEFAUT=75
readonly SEUIL_C_DEFAUT=90
readonly MINIMUM_DEFAUT=10
readonly MAX_DETAIL=15
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

afficher_aide() {
    echo "Usage : $(basename "$0") [-d <rep>] [-w <taux>] [-c <taux>] [-n <trunk>] [-M <n>] [-F <min>]"
    echo ""
    echo "  -d  Répertoire du cache (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -w  Taux d'occupation en % -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Taux d'occupation en % -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -n  Restreindre à un trunk (motif ERE sur le nom ou le numéro)"
    echo "  -M  Nombre d'appels minimum sur un trunk pour rendre un verdict (défaut: ${MINIMUM_DEFAUT})"
    echo "  -F  Âge max de l'instantané en minutes (défaut: ${FRAICHEUR_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Aucun trunk au-dessus du seuil -w, ou trop peu d'appels pour juger"
    echo "  1 = WARNING  Un trunk au moins au-dessus du seuil -w"
    echo "  2 = CRITICAL Un trunk au moins au-dessus du seuil -c"
    echo "  3 = UNKNOWN  Instantané absent, périmé ou illisible"
    exit 0
}

rep_cache="$REP_CACHE_DEFAUT"
fraicheur_max="$FRAICHEUR_DEFAUT"
seuil_warning="$SEUIL_W_DEFAUT"
seuil_critical="$SEUIL_C_DEFAUT"
motif_trunk=""
minimum_appels="$MINIMUM_DEFAUT"

while getopts "d:w:c:n:M:F:h" opt; do
    case $opt in
        d) rep_cache="${OPTARG%/}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        n) motif_trunk="$OPTARG" ;;
        M) minimum_appels="$OPTARG" ;;
        F) fraicheur_max="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - la commande jq est requise mais absente sur ce poller"
    exit $STATE_UNKNOWN
fi

fichier_cache="${rep_cache}/canaux.json"
if [[ ! -r "$fichier_cache" ]]; then
    echo "UNKNOWN - Instantané absent : ${fichier_cache} — lancer collecte_sewan_canaux.sh"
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
canaux_total=$(jq -r '.inventaire.canaux // 0' "$fichier_cache")
sans_trafic=$(jq -r '.inventaire.sans_trafic // 0' "$fichier_cache")

nb_examines=0; nb_warning=0; nb_critical=0; nb_sans_capacite=0
pic_max=0; pic_max_trunk=""; occupation_max=0
detail=""; nb_aff=0

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r etiquette numero pic appels canaux occupation; do
    [[ -z "$etiquette" ]] && continue
    [[ -n "$motif_trunk" ]] && [[ ! "$etiquette" =~ $motif_trunk ]] && [[ ! "$numero" =~ $motif_trunk ]] && continue
    [[ "$appels" =~ ^[0-9]+$ ]] || appels=0
    (( appels < minimum_appels )) && continue
    (( nb_examines++ ))
    [[ "$pic" =~ ^[0-9]+$ ]] || pic=0
    (( pic > pic_max )) && { pic_max="$pic"; pic_max_trunk="$etiquette"; }

    # Sans capacité déclarée, le rapprochement CDR / trunk n'a pas abouti : le
    # pic reste publié, mais aucun taux ne peut être calculé ni comparé.
    if [[ -z "$canaux" || "$canaux" == "null" || "$canaux" == "0" ]]; then
        (( nb_sans_capacite++ ))
        continue
    fi

    verdict=$(awk -v v="$occupation" -v w="$seuil_warning" -v c="$seuil_critical" \
        'BEGIN { if (v >= c) print "c"; else if (v >= w) print "w"; else print "o" }')
    taux=$(printf '%.1f' "$occupation" 2>/dev/null) || taux=0
    awk -v a="$occupation" -v b="$occupation_max" 'BEGIN { exit !(a > b) }' && occupation_max="$occupation"

    case "$verdict" in
        c) (( nb_critical++ ))
           (( nb_aff < MAX_DETAIL )) && { detail+="${etiquette} ${pic}/${canaux} canaux (${taux}%) / "; (( nb_aff++ )); } ;;
        w) (( nb_warning++ ))
           (( nb_aff < MAX_DETAIL )) && { detail+="${etiquette} ${pic}/${canaux} canaux (${taux}%) / "; (( nb_aff++ )); } ;;
    esac
done < <(jq -r '
    .trunks[]?
    | [ (.trunk // .trunkNumber // "?"), (.trunkNumber // ""), (.pic // 0),
        (.appels // 0), (.canaux // ""), (.occupation // 0) ]
    | map(if . == null then "" else tostring end) | join("\u001f")' "$fichier_cache" 2>/dev/null)

exposes=$(( nb_warning + nb_critical ))
(( exposes > nb_aff )) && detail+="(+$(( exposes - nb_aff )) autres) / "
[[ "$tronque" == "true" ]] && detail+="[collecte tronquée, pics minorés] "
(( nb_sans_capacite > 0 )) && detail+="[${nb_sans_capacite} trunk(s) sans capacité déclarée] "

occupation_max_aff=$(printf '%.1f' "$occupation_max" 2>/dev/null) || occupation_max_aff=0
perf="'trunks_examines'=${nb_examines};;;0 'trunks_satures'=${nb_critical};;;0 'trunks_charges'=${nb_warning};;;0 'pic_canaux'=${pic_max};;;0 'occupation_max'=${occupation_max_aff}%;${seuil_warning};${seuil_critical};0;100 'canaux_declares'=${canaux_total};;;0 'trunks_sans_trafic'=${sans_trafic};;;0"

# La nuit et hors heures d'ouverture aucun trunk n'atteint le volume minimum :
# c'est le régime normal, pas une anomalie à signaler.
if (( nb_examines == 0 )); then
    echo "OK - Aucun trunk avec au moins ${minimum_appels} appel(s) sur ${fenetre} min, pas de saturation possible ${detail% / } | ${perf}"
    exit $STATE_OK
fi
if (( nb_critical > 0 )); then
    echo "CRITICAL - ${nb_critical} trunk(s) au-dessus de ${seuil_critical}% d'occupation sur ${fenetre} min -> ${detail% / } | ${perf}"
    exit $STATE_CRITICAL
elif (( nb_warning > 0 )); then
    echo "WARNING - ${nb_warning} trunk(s) au-dessus de ${seuil_warning}% d'occupation sur ${fenetre} min -> ${detail% / } | ${perf}"
    exit $STATE_WARNING
fi
echo "OK - ${nb_examines} trunk(s) sous ${seuil_warning}% d'occupation sur ${fenetre} min, pic à ${pic_max} canaux (${pic_max_trunk}) ${detail% / } | ${perf}"
exit $STATE_OK
