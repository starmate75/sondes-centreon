#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_seismes.sh
# Description : Séismes récents autour d'un point, d'après le service FDSN
#               du Centre sismologique euro-méditerranéen (EMSC, sans clé ;
#               en France, données du RéNaSS). Seuils sur la magnitude du
#               plus fort séisme dans le rayon et la fenêtre de temps. Les
#               secousses de magnitude ~2 relevées en journée en Bretagne
#               sont pour la plupart des tirs de carrière : défaut à 3 et 4.
# Date        : 2026-10-09
# Version     : 1.2
# Usage       : ./check_seismes.sh -l <lat,lon> [-R <km>] [-H <heures>] [-w <mag>] [-c <mag>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   150 km autour de Quimperlé, dernières 24 h :
#   ./check_seismes.sh -l 47.8725,-3.5547
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_seismes.sh -l "$_HOSTPOSITION$" -R "$_SERVICERAYON$" -H "$_SERVICEHORIZON$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly API="https://www.seismicportal.eu/fdsnws/event/1/query"
export LC_ALL=C

afficher_aide() {
    echo "Usage : $(basename "$0") -l <lat,lon> [-R <km>] [-H <heures>] [-w <mag>] [-c <mag>] [-t <timeout>]"
    echo ""
    echo "  -l  Position du centre, latitude,longitude (obligatoire)"
    echo "  -R  Rayon en km (défaut: 150)"
    echo "  -H  Fenêtre de temps en heures (défaut: 24)"
    echo "  -w  Magnitude WARNING (défaut: 3)"
    echo "  -c  Magnitude CRITICAL (défaut: 4)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

position=""
rayon=150
horizon=24
seuil_warning=3
seuil_critical=4
timeout=20

while getopts "l:R:H:w:c:t:h" opt; do
    case $opt in
        l) position="$OPTARG" ;;
        R) rayon="${OPTARG:-$rayon}" ;;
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

debut=$(date -u -d "-${horizon} hours" +%Y-%m-%dT%H:%M:%S)
degres=$(awk -v r="$rayon" 'BEGIN { printf "%.3f", r / 111.195 }')
reponse=$(curl -s --max-time "$timeout" -w '\n%{http_code}' "${API}?lat=${latitude}&lon=${longitude}&maxradius=${degres}&starttime=${debut}&format=json&limit=500" 2>/dev/null)
code=$?
[[ $code -ne 0 ]] && { echo "UNKNOWN - Service EMSC injoignable (curl exit ${code})"; exit $UNKNOWN; }
code_http=${reponse##*$'\n'}
json=${reponse%$'\n'*}
perfdata_base="'magnitude_max'=%s;${seuil_warning};${seuil_critical};0 'seismes'=%s;;;0"
# FDSN répond 204 sans corps quand aucun événement ne correspond
if [[ "$code_http" == "204" ]]; then
    echo "OK - Aucun séisme à moins de ${rayon} km depuis ${horizon} h | $(printf "$perfdata_base" 0 0)"
    exit $OK
fi
[[ "$code_http" != "200" ]] && { echo "UNKNOWN - Service EMSC : réponse HTTP ${code_http}"; exit $UNKNOWN; }

# Plus fort séisme : magnitude<US>heure<US>lat<US>lon<US>région<US>nombre
resultat=$(jq -r '.features | length as $n | if $n == 0 then "0" else
    (map(.properties) | max_by(.mag)) | [.mag, .time, .lat, .lon, .flynn_region, $n] | map(tostring) | join("\u001f") end' <<< "$json" 2>/dev/null)
[[ -z "$resultat" ]] && { echo "UNKNOWN - Réponse EMSC illisible"; exit $UNKNOWN; }
if [[ "$resultat" == "0" ]]; then
    echo "OK - Aucun séisme à moins de ${rayon} km depuis ${horizon} h | $(printf "$perfdata_base" 0 0)"
    exit $OK
fi
IFS=$'\x1f' read -r mag heure la lo region nombre <<< "$resultat"
distance=$(awk -v a="$latitude" -v b="$longitude" -v c="$la" -v d="$lo" 'BEGIN {
    r = atan2(0, -1) / 180; x = sin((c - a) * r / 2) ^ 2 + cos(a * r) * cos(c * r) * sin((d - b) * r / 2) ^ 2
    printf "%.0f", 12742 * atan2(sqrt(x), sqrt(1 - x)) }')
etat=$(awk -v m="$mag" -v w="$seuil_warning" -v c="$seuil_critical" 'BEGIN { print (m >= c) ? 2 : (m >= w) ? 1 : 0 }')
case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
echo "${l} - ${nombre} séisme(s) à moins de ${rayon} km depuis ${horizon} h — le plus fort : magnitude ${mag} le $(date -d "$heure" '+%d/%m à %Hh%M') à ${distance} km (${la}, ${lo}) | $(printf "$perfdata_base" "$mag" "$nombre")"
exit "$etat"
