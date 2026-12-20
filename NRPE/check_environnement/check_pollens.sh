#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_pollens.sh
# Description : Concentration de pollens prévue dans les -H heures (maximum
#               horaire, grains/m³) pour six taxons, d'après le modèle
#               européen CAMS (Copernicus) servi par l'API qualité de l'air
#               d'Open-Meteo, sans clé. Le RNSA ne publie pas d'API : ses
#               bulletins ne sont pas exploitables par une sonde.
#               Seuils par défaut par taxon (WARNING / CRITICAL), d'après
#               les niveaux de risque allergique usuels :
#                 aulne 30/100, bouleau 30/100, graminees 20/50,
#                 armoise 10/30, olivier 50/200, ambroisie 5/20.
#               -w et -c remplacent un ou plusieurs seuils
#               (« graminees=15,bouleau=20 ») ; -T restreint aux taxons
#               suivis. Hors saison, tout vaut 0 : c'est normal.
# Date        : 2026-10-09
# Version     : 1.1
# Usage       : ./check_pollens.sh -l <lat,lon> [-T <taxons>] [-H <heures>] [-w <taxon=val,…>] [-c <taxon=val,…>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Quimperlé, tous les pollens :
#   ./check_pollens.sh -l 47.8725,-3.5547
#
#   Graminées et bouleau seulement, seuils plus bas :
#   ./check_pollens.sh -l 47.8725,-3.5547 -T graminees,bouleau -w graminees=10 -c graminees=30
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_pollens.sh -l "$_HOSTPOSITION$" -T "$_SERVICETAXONS$" -H "$_SERVICEHORIZON$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
#   (macros du service et de l'hôte, un champ vide = valeur par défaut)
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')
readonly API="https://air-quality-api.open-meteo.com/v1/air-quality"
export LC_ALL=C

# taxon français → variable Open-Meteo, seuils par défaut
declare -A VARIABLE=([aulne]=alder_pollen [bouleau]=birch_pollen [graminees]=grass_pollen [armoise]=mugwort_pollen [olivier]=olive_pollen [ambroisie]=ragweed_pollen)
declare -A SEUIL_W=([aulne]=30 [bouleau]=30 [graminees]=20 [armoise]=10 [olivier]=50 [ambroisie]=5)
declare -A SEUIL_C=([aulne]=100 [bouleau]=100 [graminees]=50 [armoise]=30 [olivier]=200 [ambroisie]=20)
readonly ORDRE="graminees bouleau aulne armoise ambroisie olivier"

afficher_aide() {
    echo "Usage : $(basename "$0") -l <lat,lon> [-T <taxons>] [-H <heures>] [-w <taxon=val,…>] [-c <taxon=val,…>] [-t <timeout>]"
    echo ""
    echo "  -l  Position, latitude,longitude (obligatoire)"
    echo "  -T  Taxons suivis, séparés par des virgules : ${ORDRE// /, } (défaut: tous)"
    echo "  -H  Horizon en heures (défaut: 24)"
    echo "  -w  Seuils WARNING en grains/m³ à remplacer, ex. graminees=15,bouleau=20"
    echo "  -c  Seuils CRITICAL en grains/m³ à remplacer, même forme"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Applique une liste « taxon=valeur,… » à un tableau de seuils
remplacer_seuils() {
    local -n tableau=$1
    local paire taxon valeur
    IFS=',' read -ra paires <<< "$2"
    for paire in "${paires[@]}"; do
        [[ -z "$paire" ]] && continue
        taxon=${paire%%=*}; valeur=${paire#*=}
        [[ -n "${VARIABLE[$taxon]:-}" && "$valeur" =~ ^[0-9.]+$ ]] || { echo "UNKNOWN - Seuil invalide : ${paire} (taxon=valeur)"; exit $UNKNOWN; }
        tableau[$taxon]=$valeur
    done
}

position=""
taxons=""
horizon=24
timeout=20

while getopts "l:T:H:w:c:t:h" opt; do
    case $opt in
        l) position="$OPTARG" ;;
        T) taxons="$OPTARG" ;;
        H) horizon="${OPTARG:-$horizon}" ;;
        w) remplacer_seuils SEUIL_W "$OPTARG" ;;
        c) remplacer_seuils SEUIL_C "$OPTARG" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$position" =~ ^(-?[0-9.]+),(-?[0-9.]+)$ ]] || { echo "UNKNOWN - Position manquante ou invalide (-l latitude,longitude)"; exit $UNKNOWN; }
latitude=${BASH_REMATCH[1]}
longitude=${BASH_REMATCH[2]}
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }
suivis=()
IFS=', ' read -ra liste <<< "${taxons:-$ORDRE}"
for t in "${liste[@]}"; do
    [[ -z "$t" ]] && continue
    [[ -n "${VARIABLE[$t]:-}" ]] || { echo "UNKNOWN - Taxon inconnu : ${t} (${ORDRE// /, })"; exit $UNKNOWN; }
    suivis+=("$t")
done

variables=$(for t in "${suivis[@]}"; do printf '%s,' "${VARIABLE[$t]}"; done)
jours=$(( horizon / 24 + 2 ))
(( jours > 5 )) && jours=5
json=$(curl -s --max-time "$timeout" "${API}?latitude=${latitude}&longitude=${longitude}&hourly=${variables%,}&timeformat=unixtime&forecast_days=${jours}" 2>/dev/null)
code=$?
[[ $code -ne 0 || -z "$json" ]] && { echo "UNKNOWN - API Open-Meteo injoignable (curl exit ${code})"; exit $UNKNOWN; }
jq -e '.hourly.time' <<< "$json" &>/dev/null || { echo "UNKNOWN - Réponse illisible : $(jq -r '.reason // "JSON invalide"' <<< "$json" 2>/dev/null)"; exit $UNKNOWN; }

maintenant=$(date +%s)
etat=$OK
details=()
perfdata=""
jours_fr=("" lun. mar. mer. jeu. ven. sam. dim.)
for t in "${suivis[@]}"; do
    IFS=$'\x1f' read -r maxi quand <<< "$(jq -r --arg v "${VARIABLE[$t]}" --argjson d "$(( maintenant - 3600 ))" --argjson f "$(( maintenant + horizon * 3600 ))" '
        .hourly as $h | [range(0; $h.time | length) | select($h.time[.] >= $d and $h.time[.] <= $f) | {t: $h.time[.], v: ($h[$v][.] // 0)}]
        | (max_by(.v) // {t: 0, v: 0}) | "\(.v)\u001f\(.t)"' <<< "$json")"
    maxi=$(printf '%.0f' "${maxi:-0}")
    perfdata+="'${t}'=${maxi};${SEUIL_W[$t]};${SEUIL_C[$t]};0 "
    niveau=$(awk -v v="$maxi" -v w="${SEUIL_W[$t]}" -v c="${SEUIL_C[$t]}" 'BEGIN { print (v >= c) ? 2 : (v >= w) ? 1 : 0 }')
    (( niveau > etat )) && etat=$niveau
    if (( maxi > 0 )); then
        moment="${jours_fr[$(date -d "@${quand}" +%u)]} $(date -d "@${quand}" +%H)h"
        case $niveau in
            2) details+=("${t^^} ${maxi} (fort, ${moment})") ;;
            1) details+=("${t^^} ${maxi} (moyen, ${moment})") ;;
            *) details+=("${t} ${maxi}") ;;
        esac
    fi
done

case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
if (( ${#details[@]} == 0 )); then
    texte="aucun pollen prévu dans les ${horizon} h (${#suivis[@]} taxon(s) suivi(s))"
else
    texte="maxima sur ${horizon} h en grains/m³ : $(printf '%s / ' "${details[@]}")"
    texte=${texte% / }
fi
echo "${l} - Pollens : ${texte} | ${perfdata% }"
exit "$etat"
