#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_qualite_air.sh
# Description : Qualité de l'air actuelle et prévue sur -H heures, indice
#               européen (EAQI, Agence européenne pour l'environnement)
#               calculé par le modèle CAMS (Copernicus) et servi par l'API
#               qualité de l'air d'Open-Meteo, sans clé. Remplace Atmo Data
#               (compte nécessaire) au prix d'une maille de 10 km.
#               Classes de l'indice : 0-20 bon, 20-40 moyen, 40-60 dégradé,
#               60-80 mauvais, 80-100 très mauvais, au-delà extrêmement
#               mauvais. L'état porte sur le pire indice entre maintenant
#               et l'horizon ; le polluant qui fixe l'indice est nommé.
# Date        : 2026-10-09
# Version     : 1.1
# Usage       : ./check_qualite_air.sh -l <lat,lon> [-H <heures>] [-w <indice>] [-c <indice>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Domicile, alerte dès un air « mauvais » :
#   ./check_qualite_air.sh -l 47.8725,-3.5547
#
#   Alerte dès « dégradé », sur 48 h :
#   ./check_qualite_air.sh -l 47.8725,-3.5547 -H 48 -w 40 -c 60
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_qualite_air.sh -l "$_HOSTPOSITION$" -H "$_SERVICEHORIZON$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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

afficher_aide() {
    echo "Usage : $(basename "$0") -l <lat,lon> [-H <heures>] [-w <indice>] [-c <indice>] [-t <timeout>]"
    echo ""
    echo "  -l  Position, latitude,longitude (obligatoire)"
    echo "  -H  Horizon de prévision en heures (défaut: 24)"
    echo "  -w  Indice européen WARNING (défaut: 60, air mauvais)"
    echo "  -c  Indice européen CRITICAL (défaut: 80, air très mauvais)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Libellé de la classe d'un indice européen
classe() {
    awk -v i="$1" 'BEGIN { print (i < 20) ? "bon" : (i < 40) ? "moyen" : (i < 60) ? "dégradé" : (i < 80) ? "mauvais" : (i < 100) ? "très mauvais" : "extrêmement mauvais" }'
}

position=""
horizon=24
seuil_warning=60
seuil_critical=80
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
(( jours > 5 )) && jours=5
indices="european_aqi,european_aqi_pm2_5,european_aqi_pm10,european_aqi_ozone,european_aqi_nitrogen_dioxide,european_aqi_sulphur_dioxide"
json=$(curl -s --max-time "$timeout" "${API}?latitude=${latitude}&longitude=${longitude}&current=${indices},pm2_5,pm10,ozone,nitrogen_dioxide&hourly=${indices}&timeformat=unixtime&forecast_days=${jours}" 2>/dev/null)
code=$?
[[ $code -ne 0 || -z "$json" ]] && { echo "UNKNOWN - API Open-Meteo injoignable (curl exit ${code})"; exit $UNKNOWN; }
jq -e '.current.european_aqi != null' <<< "$json" &>/dev/null || { echo "UNKNOWN - Pas d'indice de qualité de l'air : $(jq -r '.reason // "réponse incomplète"' <<< "$json" 2>/dev/null)"; exit $UNKNOWN; }

maintenant=$(date +%s)
# indice actuel<US>polluant actuel<US>indice maxi<US>heure du maxi<US>polluant du maxi<US>pm2.5<US>pm10<US>ozone<US>no2
IFS=$'\x1f' read -r indice polluant maxi quand polluant_maxi pm25 pm10 o3 no2 <<< "$(jq -r --argjson d "$maintenant" --argjson f "$(( maintenant + horizon * 3600 ))" '
    def dominant($o): [["PM2.5", $o.european_aqi_pm2_5], ["PM10", $o.european_aqi_pm10], ["ozone", $o.european_aqi_ozone], ["NO2", $o.european_aqi_nitrogen_dioxide], ["SO2", $o.european_aqi_sulphur_dioxide]] | map(select(.[1] != null)) | max_by(.[1]) | .[0] // "?";
    .current as $c | .hourly as $h
    | [range(0; $h.time | length) | select($h.time[.] >= $d and $h.time[.] <= $f and $h.european_aqi[.] != null) | . as $i
       | {t: $h.time[$i], v: $h.european_aqi[$i], p: dominant({european_aqi_pm2_5: $h.european_aqi_pm2_5[$i], european_aqi_pm10: $h.european_aqi_pm10[$i], european_aqi_ozone: $h.european_aqi_ozone[$i], european_aqi_nitrogen_dioxide: $h.european_aqi_nitrogen_dioxide[$i], european_aqi_sulphur_dioxide: $h.european_aqi_sulphur_dioxide[$i]})}]
    | (max_by(.v) // {t: 0, v: $c.european_aqi, p: ""}) as $m
    | [$c.european_aqi, dominant($c), $m.v, $m.t, $m.p, $c.pm2_5, $c.pm10, $c.ozone, $c.nitrogen_dioxide] | map(tostring) | join("\u001f")' <<< "$json")"

pire=$(awk -v a="$indice" -v b="$maxi" 'BEGIN { print (b > a) ? b : a }')
etat=$(awk -v i="$pire" -v w="$seuil_warning" -v c="$seuil_critical" 'BEGIN { print (i >= c) ? 2 : (i >= w) ? 1 : 0 }')
case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac

texte="Air $(classe "$indice") (indice européen ${indice}, ${polluant})"
if awk -v a="$indice" -v b="$maxi" 'BEGIN { exit !(b > a) }'; then
    jours_fr=("" lun. mar. mer. jeu. ven. sam. dim.)
    moment="${jours_fr[$(date -d "@${quand}" +%u)]} $(date -d "@${quand}" +%H)h"
    texte+=" — pire prévu sur ${horizon} h : $(classe "$maxi"), indice ${maxi} ${moment} (${polluant_maxi})"
else
    texte+=" — pas de dégradation prévue sur ${horizon} h"
fi
echo "${l} - ${texte} / PM2.5 ${pm25} µg/m³, ozone ${o3} µg/m³ | 'indice'=${indice};${seuil_warning};${seuil_critical};0; 'indice_max_prevu'=${maxi};${seuil_warning};${seuil_critical};0; 'pm2_5'=${pm25}ug/m3;;;0; 'pm10'=${pm10}ug/m3;;;0; 'ozone'=${o3}ug/m3;;;0; 'no2'=${no2}ug/m3;;;0;"
exit "$etat"
