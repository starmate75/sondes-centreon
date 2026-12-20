#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_temperature_mer.sh
# Description : Température de l'eau de mer en surface au plus près d'un point
#               de côte (API marine Open-Meteo, sans clé, modèle de courants
#               Météo-France, maille d'environ 8 km : c'est une analyse de
#               modèle, aucune bouée publique n'existe sur ce littoral). La
#               sortie donne le point de modèle réellement utilisé et, avec
#               -r, sa distance et sa direction depuis un lieu de référence
#               (une plage). Valeur actuelle,
#               évolution sur 7 jours, mini et maxi prévus sur 48 h. Sans
#               seuil, la sonde informe seulement (toujours OK) ; -w/-c sont
#               des températures MINIMALES (alerte quand l'eau descend
#               en dessous).
# Date        : 2026-10-09
# Version     : 1.2
# Usage       : ./check_temperature_mer.sh -l <lat,lon> [-r <lat,lon>] [-N <nom>] [-m <modèle>] [-w <°C>] [-c <°C>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Au large du Pouldu, situé par rapport à la plage des Grands Sables :
#   ./check_temperature_mer.sh -l 47.72,-3.54 -r 47.766,-3.545 -N "Pouldu (plage des Grands Sables)"
#
#   Alerte sous 16 °C, critique sous 14 °C :
#   ./check_temperature_mer.sh -l 47.72,-3.54 -w 16 -c 14
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_temperature_mer.sh -l "$_SERVICEPOSITIONMER$" -r "$_SERVICEREFERENCE$" -N "$_SERVICENOMREFERENCE$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
export LC_ALL=C

afficher_aide() {
    echo "Usage : $(basename "$0") -l <lat,lon> [-r <lat,lon>] [-N <nom>] [-m <modèle>] [-w <°C>] [-c <°C>] [-t <timeout>]"
    echo ""
    echo "  -l  Position en mer, latitude,longitude (obligatoire) : la maille de mer la plus proche est retenue"
    echo "  -r  Lieu de référence, latitude,longitude, pour donner la distance du point de mesure (défaut: aucun)"
    echo "  -N  Nom du lieu de référence (défaut: point de référence)"
    echo "  -m  Modèle Open-Meteo (défaut: meteofrance_currents, la maille la plus fine)"
    echo "  -w  Température WARNING : alerte en dessous, en °C (défaut: aucune)"
    echo "  -c  Température CRITICAL : critique en dessous, en °C (défaut: aucune)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

position=""
reference=""
nom_reference="point de référence"
modele="meteofrance_currents"
seuil_warning=""
seuil_critical=""
timeout=20

while getopts "l:r:N:m:w:c:t:h" opt; do
    case $opt in
        l) position="$OPTARG" ;;
        r) reference="$OPTARG" ;;
        N) nom_reference="${OPTARG:-$nom_reference}" ;;
        m) modele="${OPTARG:-$modele}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$position" =~ ^(-?[0-9.]+),(-?[0-9.]+)$ ]] || { echo "UNKNOWN - Position manquante ou invalide (-l latitude,longitude)"; exit $UNKNOWN; }
latitude=${BASH_REMATCH[1]}
longitude=${BASH_REMATCH[2]}
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

json=$(curl -s --max-time "$timeout" "${API}?latitude=${latitude}&longitude=${longitude}&hourly=sea_surface_temperature&current=sea_surface_temperature&timeformat=unixtime&past_days=7&forecast_days=3&cell_selection=sea&models=${modele}" 2>/dev/null)
code=$?
[[ $code -ne 0 || -z "$json" ]] && { echo "UNKNOWN - API marine Open-Meteo injoignable (curl exit ${code})"; exit $UNKNOWN; }
jq -e '.current.sea_surface_temperature != null' <<< "$json" &>/dev/null || { echo "UNKNOWN - Pas de température de l'eau à cette position : $(jq -r '.reason // "point à terre ou hors modèle"' <<< "$json" 2>/dev/null)"; exit $UNKNOWN; }

maintenant=$(date +%s)
# actuelle<US>il y a 7 jours<US>mini 48 h<US>maxi 48 h
IFS=$'\x1f' read -r eau eau_7j eau_min eau_max <<< "$(jq -r --argjson n "$maintenant" '
    .hourly as $h | [range(0; $h.time | length) | {t: $h.time[.], v: $h.sea_surface_temperature[.]} | select(.v != null)] as $s
    | ([$s[] | select(.t <= $n - 7 * 86400)] | last.v) as $avant
    | [$s[] | select(.t >= $n and .t <= $n + 48 * 3600) | .v] as $prev
    | [.current.sea_surface_temperature, ($avant // ""), ($prev | min // ""), ($prev | max // "")] | map(tostring) | join("\u001f")' <<< "$json")"

# Point de modèle réellement utilisé, et sa position depuis la référence
IFS=$'\x1f' read -r lat_m lon_m <<< "$(jq -r '[.latitude, .longitude] | map(tostring) | join("\u001f")' <<< "$json")"
lieu=$(awk -v la="$lat_m" -v lo="$lon_m" 'BEGIN { printf "%.2f N %.2f %s", la, (lo < 0 ? -lo : lo), (lo < 0 ? "O" : "E") }')
if [[ "$reference" =~ ^(-?[0-9.]+),(-?[0-9.]+)$ ]]; then
    lieu+=$(awk -v la="$lat_m" -v lo="$lon_m" -v rla="${BASH_REMATCH[1]}" -v rlo="${BASH_REMATCH[2]}" -v nom="$nom_reference" 'BEGIN {
        r = atan2(0, -1) / 180
        dy = (la - rla) * 111.2; dx = (lo - rlo) * 111.2 * cos(rla * r)
        az = (atan2(dx, dy) / r + 360) % 360
        split("N NE E SE S SO O NO", p, " ")
        printf ", à %.0f km au %s du %s", sqrt(dx * dx + dy * dy), p[int(((az + 22.5) % 360) / 45) + 1], nom }')
fi

evolution=""
if [[ -n "$eau_7j" ]]; then
    evolution=$(awk -v a="$eau" -v b="$eau_7j" 'BEGIN { d = a - b; if (d > -0.05 && d < 0.05) print "stable sur 7 jours"; else printf "%+.1f °C en 7 jours", d }')
fi
prevision=""
[[ -n "$eau_min" ]] && prevision="prévue entre ${eau_min} et ${eau_max} °C sur 48 h"
details=$(printf '%s\n' "$evolution" "$prevision" | sed '/^$/d' | paste -sd'/' | sed 's|/| / |g')
[[ -n "$details" ]] && details=" (${details})"

etat=$(awk -v t="$eau" -v w="$seuil_warning" -v c="$seuil_critical" 'BEGIN { print (c != "" && t < c + 0) ? 2 : (w != "" && t < w + 0) ? 1 : 0 }')
case $etat in
    2) l="CRITICAL"; seuil=" — sous le seuil de ${seuil_critical} °C" ;;
    1) l="WARNING"; seuil=" — sous le seuil de ${seuil_warning} °C" ;;
    *) l="OK"; seuil="" ;;
esac
echo "${l} - Eau de mer à ${eau} °C${details}${seuil} — point de modèle ${lieu} | 'eau'=${eau}C;${seuil_warning:+${seuil_warning}:};${seuil_critical:+${seuil_critical}:};; 'eau_7j'=${eau_7j:-${eau}}C;;;;"
exit "$etat"
