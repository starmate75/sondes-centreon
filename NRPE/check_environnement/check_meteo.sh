#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_meteo.sh
# Description : Météo d'un lieu par l'API Open-Meteo (sans clé), modèles de
#               Météo-France (AROME 1,3 km puis ARPEGE). Quatre modes :
#               temperature : actuelle, ressentie, mini/maxi des -H heures ;
#                             seuils sur la température actuelle seulement,
#                             le mini/maxi prévu est affiché pour information.
#               temps       : temps actuel, pluie cumulée sur -H heures ;
#                             orage, neige, pluie verglaçante prévus → WARNING,
#                             seuils -w/-c sur le cumul de pluie (mm).
#               vent        : vent actuel, rafale maxi prévue sur -H heures
#                             avec son heure et sa direction ; seuils -w/-c
#                             sur les rafales (km/h).
#               uv          : indice UV actuel et maximum des -H heures avec
#                             son heure, échelle OMS (3 modéré, 6 fort,
#                             8 très fort, 11 extrême) ; seuils -w/-c sur
#                             l'indice. Météo-France ne calcule pas l'UV :
#                             ce mode utilise le modèle par défaut
#                             d'Open-Meteo.
# Version     : 1.6
# Modif       : 1.6 : tableau des jours renommé, il masquait une variable
# Usage       : ./check_meteo.sh -m <temperature|temps|vent|uv> [-p <lat,lon>] [-H <heures>] [-w <seuil>] [-c <seuil>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Température à Quimperlé, gel ou chaleur sur les 24 h :
#   ./check_meteo.sh -m temperature
#
#   Pluie : alerte à 15 mm sur 24 h, critique à 30 mm :
#   ./check_meteo.sh -m temps -w 15 -c 30
#
#   Tempête : rafales prévues sur 48 h, alerte à 70 km/h, critique à 100 km/h :
#   ./check_meteo.sh -m vent -H 48
#
#   Indice UV du jour :
#   ./check_meteo.sh -m uv
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_meteo.sh -m "$_SERVICEMODE$" -p "$_HOSTPOSITION$" -H "$_SERVICEHORIZON$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly API="https://api.open-meteo.com/v1/forecast"
export LC_ALL=C

afficher_aide() {
    echo "Usage : $(basename "$0") -m <temperature|temps|vent|uv> [-p <lat,lon>] [-H <heures>] [-w <seuil>] [-c <seuil>] [-t <timeout>]"
    echo ""
    echo "  -m  Mode : temperature, temps, vent ou uv (obligatoire)"
    echo "  -p  Position, latitude,longitude (défaut: 47.8725,-3.5547, Quimperlé)"
    echo "  -H  Horizon de prévision en heures (défaut: 24)"
    echo "  -w  Seuil WARNING :"
    echo "        temperature : plage bas:haut en °C, hors plage = alerte (défaut: 0:30)"
    echo "        temps       : cumul de pluie en mm (défaut: 20)"
    echo "        vent        : rafale en km/h (défaut: 70)"
    echo "        uv          : indice UV (défaut: 6)"
    echo "  -c  Seuil CRITICAL, même forme (défaut: -5:35 / 40 / 100 / 8)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Codes météo WMO utilisés par Open-Meteo
libelle_temps() {
    case $1 in
        0) echo "ciel clair" ;;
        1) echo "plutôt dégagé" ;;
        2) echo "partiellement nuageux" ;;
        3) echo "couvert" ;;
        45|48) echo "brouillard" ;;
        51|53|55) echo "bruine" ;;
        56|57) echo "bruine verglaçante" ;;
        61) echo "pluie faible" ;;
        63) echo "pluie modérée" ;;
        65) echo "pluie forte" ;;
        66|67) echo "pluie verglaçante" ;;
        71|73|75) echo "neige" ;;
        77) echo "grains de neige" ;;
        80|81) echo "averses" ;;
        82) echo "fortes averses" ;;
        85|86) echo "averses de neige" ;;
        95) echo "orage" ;;
        96|99) echo "orage avec grêle" ;;
        *) echo "code météo $1" ;;
    esac
}

# Direction en degrés → point cardinal
direction() {
    local points=(N NE E SE S SO O NO)
    echo "${points[$(( ( ($1 + 22) % 360 ) / 45 ))]}"
}

# Heure d'une prévision, précédée du jour si ce n'est pas aujourd'hui
quand() {
    local abreges=("" lun. mar. mer. jeu. ven. sam. dim.)
    if [[ "$(date -d "@$1" +%F)" == "$(date +%F)" ]]; then date -d "@$1" +%Hh%M
    else echo "${abreges[$(date -d "@$1" +%u)]} $(date -d "@$1" +%Hh%M)"; fi
}

mode=""
position="47.8725,-3.5547"
horizon=24
seuil_warning=""
seuil_critical=""
timeout=20

while getopts "m:p:H:w:c:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        p) position="${OPTARG:-$position}" ;;
        H) horizon="${OPTARG:-$horizon}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

case $mode in
    temperature) : "${seuil_warning:=0:30}"; : "${seuil_critical:=-5:35}" ;;
    temps)       : "${seuil_warning:=20}";   : "${seuil_critical:=40}" ;;
    vent)        : "${seuil_warning:=70}";   : "${seuil_critical:=100}" ;;
    uv)          : "${seuil_warning:=6}";    : "${seuil_critical:=8}" ;;
    *) echo "UNKNOWN - Mode manquant ou inconnu (-m temperature, temps, vent ou uv)"; exit $UNKNOWN ;;
esac
[[ "$position" =~ ^(-?[0-9.]+),(-?[0-9.]+)$ ]] || { echo "UNKNOWN - Position invalide (-p latitude,longitude)"; exit $UNKNOWN; }
latitude=${BASH_REMATCH[1]}
longitude=${BASH_REMATCH[2]}
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

jours=$(( horizon / 24 + 2 ))
(( jours > 16 )) && jours=16
json=$(curl -s --max-time "$timeout" "${API}?latitude=${latitude}&longitude=${longitude}&models=meteofrance_seamless&timezone=Europe%2FParis&timeformat=unixtime&wind_speed_unit=kmh&forecast_days=${jours}&current=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,cloud_cover,precipitation,wind_speed_10m,wind_gusts_10m,wind_direction_10m&hourly=temperature_2m,precipitation,weather_code,wind_speed_10m,wind_gusts_10m,wind_direction_10m" 2>/dev/null)
code=$?
[[ $code -ne 0 || -z "$json" ]] && { echo "UNKNOWN - API Open-Meteo injoignable (curl exit ${code})"; exit $UNKNOWN; }
jq -e '.current.temperature_2m' <<< "$json" &>/dev/null || { echo "UNKNOWN - Réponse illisible : $(jq -r '.reason // "JSON invalide"' <<< "$json" 2>/dev/null)"; exit $UNKNOWN; }

maintenant=$(date +%s)
fin=$(( maintenant + horizon * 3600 ))

# Heures de prévision dans l'horizon : epoch<US>temp<US>pluie<US>code<US>vent<US>rafale<US>direction
prevision=$(jq -r --argjson debut "$(( maintenant - 3600 ))" --argjson fin "$fin" '
    .hourly as $h | range(0; $h.time | length)
    | select($h.time[.] >= $debut and $h.time[.] <= $fin)
    | [$h.time[.], $h.temperature_2m[.], $h.precipitation[.], $h.weather_code[.], $h.wind_speed_10m[.], $h.wind_gusts_10m[.], $h.wind_direction_10m[.]]
    | map(. // "") | join("\u001f")
' <<< "$json")
[[ -z "$prevision" ]] && { echo "UNKNOWN - Aucune prévision horaire sur les ${horizon} h"; exit $UNKNOWN; }

IFS=$'\x1f' read -r t_act t_res humidite code_act nuages vent_act rafale_act dir_act <<< "$(jq -r '.current | [.temperature_2m, .apparent_temperature, .relative_humidity_2m, .weather_code, .cloud_cover, .wind_speed_10m, .wind_gusts_10m, .wind_direction_10m] | map(tostring) | join("\u001f")' <<< "$json")"

# Compare une valeur à un seuil simple (valeur >= seuil) ou à une plage bas:haut
hors_seuil() {
    awk -v v="$1" -v s="$2" 'BEGIN {
        if (index(s, ":")) { split(s, p, ":"); exit !((p[1] != "" && v < p[1]) || (p[2] != "" && v > p[2])) }
        exit !(v >= s) }'
}

case $mode in
temperature)
    read -r t_min h_min t_max h_max <<< "$(gawk -F'\037' 'NR == 1 || $2 < mn { mn = $2; hmn = $1 } NR == 1 || $2 > mx { mx = $2; hmx = $1 } END { print mn, hmn, mx, hmx }' <<< "$prevision")"
    etat=$OK
    franchi=""
    if hors_seuil "$t_act" "$seuil_critical"; then etat=$CRITICAL; franchi=$seuil_critical
    elif hors_seuil "$t_act" "$seuil_warning"; then etat=$WARNING; franchi=$seuil_warning; fi
    raison=""
    if [[ -n "$franchi" ]]; then
        if [[ "$franchi" == *:* ]] && awk -v t="$t_act" -v b="${franchi%%:*}" 'BEGIN { exit !(b != "" && t < b) }'; then
            raison=" sous le seuil de ${franchi%%:*} °C"
        elif [[ "$franchi" == *:* ]]; then
            raison=" au-dessus du seuil de ${franchi##*:} °C"
        else
            raison=" au-dessus du seuil de ${franchi} °C"
        fi
    fi
    alerte=""
    awk -v v="$t_min" 'BEGIN { exit !(v <= 0) }' && alerte=" — GEL prévu"
    message="${t_act} °C${raison} (ressenti ${t_res} °C, humidité ${humidite} %) — sur ${horizon} h : mini ${t_min} °C ($(quand "$h_min")), maxi ${t_max} °C ($(quand "$h_max"))${alerte}"
    perfdata="'temperature'=${t_act}C;${seuil_warning};${seuil_critical} 'ressenti'=${t_res}C 'mini_prevue'=${t_min}C 'maxi_prevue'=${t_max}C 'humidite'=${humidite}%;;;0;100"
    ;;
temps)
    read -r cumul heures_pluie <<< "$(gawk -F'\037' '{ c += $3; if ($3 >= 0.2) n++ } END { printf "%.1f %d\n", c, n }' <<< "$prevision")"
    # Phénomène dangereux le plus grave de l'horizon, avec sa première heure
    danger=$(gawk -F'\037' '
        $4 >= 95 { g = 4 } $4 == 66 || $4 == 67 || $4 == 56 || $4 == 57 { g = 3 } ($4 >= 71 && $4 <= 77) || $4 == 85 || $4 == 86 { g = 2 }
        g > meilleur { meilleur = g; code = $4; heure = $1 } { g = 0 }
        END { if (meilleur) print code, heure }' <<< "$prevision")
    etat=$OK
    if hors_seuil "$cumul" "$seuil_critical"; then etat=$CRITICAL
    elif hors_seuil "$cumul" "$seuil_warning"; then etat=$WARNING; fi
    phenomene=""
    if [[ -n "$danger" ]]; then
        read -r code_danger heure_danger <<< "$danger"
        phenomene=" — $(libelle_temps "$code_danger" | tr '[:lower:]' '[:upper:]') prévu vers $(quand "$heure_danger")"
        (( etat < WARNING )) && etat=$WARNING
    fi
    pluie="${cumul} mm sur ${heures_pluie} h"
    (( heures_pluie == 0 )) && pluie="sec (${cumul} mm)"
    message="$(libelle_temps "$code_act"), nuages ${nuages} % — pluie sur ${horizon} h : ${pluie}${phenomene}"
    perfdata="'pluie_prevue'=${cumul}mm;${seuil_warning};${seuil_critical};0 'heures_pluie'=${heures_pluie};;;0 'nuages'=${nuages}%;;;0;100"
    ;;
vent)
    read -r raf_max h_raf dir_raf vent_max <<< "$(gawk -F'\037' 'NR == 1 || $6 > r { r = $6; h = $1; d = $7 } $5 > v { v = $5 } END { print r, h, d, v }' <<< "$prevision")"
    etat=$OK
    for v in "$raf_max" "$rafale_act"; do
        if hors_seuil "$v" "$seuil_critical"; then etat=$CRITICAL
        elif hors_seuil "$v" "$seuil_warning" && (( etat < WARNING )); then etat=$WARNING; fi
    done
    message="vent ${vent_act} km/h de $(direction "${dir_act%.*}"), rafales ${rafale_act} km/h — sur ${horizon} h : rafales jusqu'à ${raf_max} km/h de $(direction "${dir_raf%.*}") ($(quand "$h_raf")), vent moyen maxi ${vent_max} km/h"
    perfdata="'vent'=${vent_act}km/h;;;0 'rafale'=${rafale_act}km/h;${seuil_warning};${seuil_critical};0 'rafale_prevue'=${raf_max}km/h;${seuil_warning};${seuil_critical};0"
    ;;
uv)
    uvjson=$(curl -s --max-time "$timeout" "${API}?latitude=${latitude}&longitude=${longitude}&timezone=Europe%2FParis&timeformat=unixtime&forecast_days=${jours}&current=uv_index&hourly=uv_index" 2>/dev/null)
    jq -e '.hourly.uv_index' <<< "$uvjson" &>/dev/null || { echo "UNKNOWN - Indice UV indisponible (Open-Meteo)"; exit $UNKNOWN; }
    uv_act=$(jq -r '.current.uv_index // 0' <<< "$uvjson")
    read -r uv_max h_uv <<< "$(jq -r --argjson d "$(( maintenant - 3600 ))" --argjson f "$fin" '
        .hourly as $h | [range(0; $h.time | length) | select($h.time[.] >= $d and $h.time[.] <= $f) | {t: $h.time[.], v: ($h.uv_index[.] // 0)}]
        | max_by(.v) | "\(.v) \(.t)"' <<< "$uvjson")"
    etat=$OK
    for v in "$uv_max" "$uv_act"; do
        if hors_seuil "$v" "$seuil_critical"; then etat=$CRITICAL
        elif hors_seuil "$v" "$seuil_warning" && (( etat < WARNING )); then etat=$WARNING; fi
    done
    niveau=$(awk -v u="$uv_max" 'BEGIN { print (u >= 11) ? "EXTRÊME" : (u >= 8) ? "TRÈS FORT" : (u >= 6) ? "fort" : (u >= 3) ? "modéré" : "faible" }')
    conseil=""
    awk -v u="$uv_max" 'BEGIN { exit !(u >= 6) }' && conseil=" — protection indispensable entre 12 h et 16 h"
    message="UV ${uv_act} maintenant — maximum ${uv_max} (${niveau}) vers $(quand "$h_uv") sur ${horizon} h${conseil}"
    perfdata="'uv'=${uv_act};${seuil_warning};${seuil_critical};0 'uv_max'=${uv_max};${seuil_warning};${seuil_critical};0"
    ;;
esac

case $etat in
    2) libelle="CRITICAL" ;;
    1) libelle="WARNING" ;;
    *) libelle="OK" ;;
esac
echo "${libelle} - ${message} | ${perfdata}"
exit "$etat"
