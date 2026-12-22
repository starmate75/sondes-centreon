#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vagues.sh
# Description : État de la mer au large d'un point de côte (API marine
#               Open-Meteo, sans clé) : hauteur, période et direction des
#               vagues maintenant, hauteur maximale prévue dans les -H
#               heures avec son heure, température de l'eau, et record du
#               point depuis octobre 2021 (début des archives du modèle).
#               Seuils -w/-c sur la hauteur maximale prévue des vagues (m).
# Date        : 2026-12-22
# Version     : 1.6
# Usage       : ./check_vagues.sh -l <lat,lon> [-H <heures>] [-w <m>] [-c <m>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Au large du Pouldu, prochaines 24 h :
#   ./check_vagues.sh -l 47.75,-3.55
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_vagues.sh -l "$_SERVICEPOSITIONMER$" -H "$_SERVICEHORIZON$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
#   (macros du service, un champ vide = valeur par défaut)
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
readonly API="https://marine-api.open-meteo.com/v1/marine"
readonly DEBUT_ARCHIVES="2021-10-01"
readonly REPERTOIRE_CACHE="/var/tmp"
export LC_ALL=C

# Temps accordé au prochain appel : -t au plus, 50 s pour l'ensemble (Centreon coupe à 60 s)
reste() {
    local r=$(( 50 - SECONDS ))
    (( r > timeout )) && r=$timeout
    (( r < 1 )) && r=1
    echo "$r"
}

afficher_aide() {
    echo "Usage : $(basename "$0") -l <lat,lon> [-H <heures>] [-w <m>] [-c <m>] [-t <timeout>]"
    echo ""
    echo "  -l  Position en mer, latitude,longitude (obligatoire)"
    echo "  -H  Horizon de prévision en heures (défaut: 24)"
    echo "  -w  Hauteur de vagues WARNING en m (défaut: 2.5)"
    echo "  -c  Hauteur de vagues CRITICAL en m (défaut: 4)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Direction d'où viennent les vagues, en degrés → point cardinal
direction() {
    local points=("du nord" "du nord-est" "de l'est" "du sud-est" "du sud" "du sud-ouest" "de l'ouest" "du nord-ouest")
    echo "${points[$(( ( ($1 + 22) % 360 ) / 45 ))]}"
}

position=""
horizon=24
seuil_warning=2.5
seuil_critical=4
timeout=20

while getopts "l:H:w:c:t:h" opt; do
    case $opt in
        l) position="$OPTARG" ;;
        H) horizon="${OPTARG:-$horizon}" ;;
        w) seuil_warning="${OPTARG:-$seuil_warning}" ;;
        c) seuil_critical="${OPTARG:-$seuil_critical}" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$position" =~ ^(-?[0-9.]+),(-?[0-9.]+)$ ]] || { echo "UNKNOWN - Position manquante ou invalide (-l latitude,longitude)"; exit $UNKNOWN; }
latitude=${BASH_REMATCH[1]}
longitude=${BASH_REMATCH[2]}
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

jours=$(( horizon / 24 + 2 ))
(( jours > 7 )) && jours=7
json=$(curl -s --max-time "$(reste)" "${API}?latitude=${latitude}&longitude=${longitude}&hourly=wave_height,wave_direction,wave_period&current=wave_height,wave_direction,wave_period,sea_surface_temperature&timeformat=unixtime&forecast_days=${jours}&cell_selection=sea" 2>/dev/null)
code=$?
[[ $code -ne 0 || -z "$json" ]] && { echo "UNKNOWN - API marine Open-Meteo injoignable (curl exit ${code})"; exit $UNKNOWN; }
jq -e '.current.wave_height != null' <<< "$json" &>/dev/null || { echo "UNKNOWN - Pas de données de vagues à cette position : $(jq -r '.reason // "point à terre ou hors modèle"' <<< "$json" 2>/dev/null)"; exit $UNKNOWN; }

maintenant=$(date +%s)
IFS=$'\x1f' read -r h_act d_act p_act eau <<< "$(jq -r '.current | [.wave_height, .wave_direction, .wave_period, (.sea_surface_temperature // "")] | map(tostring) | join("\u001f")' <<< "$json")"
IFS=$'\x1f' read -r h_max t_max d_max p_max <<< "$(jq -r --argjson d "$(( maintenant - 3600 ))" --argjson f "$(( maintenant + horizon * 3600 ))" '
    .hourly as $h | [range(0; $h.time | length) | select($h.time[.] >= $d and $h.time[.] <= $f and $h.wave_height[.] != null)
      | {t: $h.time[.], h: $h.wave_height[.], d: $h.wave_direction[.], p: $h.wave_period[.]}]
    | max_by(.h) | [.h, .t, .d, .p] | map(tostring) | join("\u001f")' <<< "$json")"
[[ -z "$h_max" || "$h_max" == "null" ]] && { echo "UNKNOWN - Aucune prévision de vagues sur ${horizon} h"; exit $UNKNOWN; }

jours_fr=("" lun. mar. mer. jeu. ven. sam. dim.)
quand=$(date -d "@${t_max}" +%Hh%M)
[[ "$(date -d "@${t_max}" +%F)" != "$(date +%F)" ]] && quand="${jours_fr[$(date -d "@${t_max}" +%u)]} ${quand}"
temperature=""
[[ -n "$eau" ]] && temperature=" — eau à ${eau} °C"

# Record du point depuis le début des archives du modèle : l'historique pèse
# ~500 Ko, on ne le relit qu'une fois par jour et on garde l'ancien cache si
# l'appel échoue
cache_record="${REPERTOIRE_CACHE}/check_vagues_record_${latitude}_${longitude}"
if [[ -z "$(find "$cache_record" -mmin -1440 2>/dev/null)" ]]; then
    historique=$(curl -s --max-time $(( 50 - SECONDS )) "${API}?latitude=${latitude}&longitude=${longitude}&hourly=wave_height&timeformat=unixtime&start_date=${DEBUT_ARCHIVES}&end_date=$(date -d yesterday +%F)&cell_selection=sea" 2>/dev/null)
    ligne=$(jq -r '.hourly as $h | [range(0; $h.time | length) | select($h.wave_height[.] != null) | {t: $h.time[.], h: $h.wave_height[.]}]
        | max_by(.h) | "\(.h) \(.t)"' <<< "$historique" 2>/dev/null)
    [[ "$ligne" =~ ^[0-9.]+\ [0-9]+$ ]] && echo "$ligne" > "${cache_record}.$$" && mv -f "${cache_record}.$$" "$cache_record"
fi
record=""
perf_record=""
if read -r r_h r_t < "$cache_record" 2>/dev/null; then
    if awk -v a="$h_act" -v r="$r_h" 'BEGIN { exit !(a > r) }'; then
        record=" — RECORD BATTU (ancien : ${r_h} m le $(date -d "@${r_t}" +%d/%m/%Y))"
    else
        record=" — record ${r_h} m le $(date -d "@${r_t}" +%d/%m/%Y)"
    fi
    perf_record=" 'record'=${r_h}m;;;0"
fi

etat=$(awk -v h="$h_max" -v w="$seuil_warning" -v c="$seuil_critical" 'BEGIN { print (h >= c) ? 2 : (h >= w) ? 1 : 0 }')
case $etat in
    2) l="CRITICAL"; nature="MER FORTE" ;;
    1) l="WARNING"; nature="mer agitée" ;;
    *) l="OK"; nature="mer calme à peu agitée" ;;
esac
echo "${l} - ${nature} : vagues de ${h_act} m de hauteur venant $(direction "${d_act%.*}"), période ${p_act} s — maximum ${h_max} m de hauteur venant $(direction "${d_max%.*}") (${quand}, période ${p_max} s) sur ${horizon} h${record}${temperature} | 'vagues'=${h_act}m;${seuil_warning};${seuil_critical};0 'vagues_max'=${h_max}m;${seuil_warning};${seuil_critical};0 'periode'=${p_act}s;;;0 'eau'=${eau:-0}C${perf_record}"
exit "$etat"
