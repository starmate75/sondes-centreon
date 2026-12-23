#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_meteo_observee.sh
# Description : Temps réellement observé à une station Météo-France (API
#               Données publiques d'observation, clé dans
#               /etc/centreon/meteofrance_credentials.conf) : mesure des
#               6 dernières minutes (température, humidité, vent, pluie,
#               visibilité, pression) et de l'heure écoulée (rafale maximale,
#               pluie, mini/maxi de température), tendance de la pression
#               sur 3 h. Alerte sur la rafale maximale de l'heure (km/h) et
#               sur le gel (température sous -g).
#               Cache : /var/tmp/centreon_mf_stations.csv (noms, 30 jours).
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_meteo_observee.sh [-s <station>] [-w <km/h>] [-c <km/h>] [-g <°C>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Lorient-Lann Bihoué, rafales 70/90 km/h, gel sous 0 °C :
#   ./check_meteo_observee.sh
#
#   Plouay, alerte gel dès 2 °C pour les semis :
#   ./check_meteo_observee.sh -s 56166005 -g 2
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_meteo_observee.sh -s "$_SERVICESTATION$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$" -g "$_SERVICEGEL$"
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
readonly API="https://public-api.meteofrance.fr/public/DPObs/v2"
readonly CREDENTIALS="/etc/centreon/meteofrance_credentials.conf"
readonly CACHE_STATIONS="/var/tmp/centreon_mf_stations.csv"
export LC_ALL=C

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    echo "Usage : $(basename "$0") [-s <station>] [-w <km/h>] [-c <km/h>] [-g <°C>] [-t <timeout>]"
    echo ""
    echo "  -s  Station Météo-France (défaut: 56185001, Lorient-Lann Bihoué)"
    echo "  -w  Rafale WARNING en km/h (défaut: 70)"
    echo "  -c  Rafale CRITICAL en km/h (défaut: 90)"
    echo "  -g  WARNING gel sous cette température en °C (défaut: 0)"
    echo "  -t  Timeout de chaque appel HTTP en secondes (défaut: 15)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Direction en degrés → rose des vents en 16 secteurs
direction() {
    local secteurs=(N NNE NE ENE E ESE SE SSE S SSO SO OSO O ONO NO NNO)
    [[ "$1" =~ ^[0-9.]+$ ]] || return
    echo "${secteurs[$(awk -v d="$1" 'BEGIN { printf "%d", ((d + 11.25) % 360) / 22.5 }')]}"
}

# Appel de l'API d'observation (chemin et paramètres en argument)
appel() {
    curl -s --max-time "$timeout" --config <(option_curl header "apikey: ${cle}") "${API}/$1" 2>/dev/null
}

station=56185001
seuil_warning=70
seuil_critical=90
gel=0
timeout=15

while getopts "s:w:c:g:t:h" opt; do
    case $opt in
        s) station="${OPTARG:-$station}" ;;
        w) seuil_warning="${OPTARG:-$seuil_warning}" ;;
        c) seuil_critical="${OPTARG:-$seuil_critical}" ;;
        g) gel="${OPTARG:-$gel}" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$station" =~ ^[0-9]{8}$ ]] || { echo "UNKNOWN - Identifiant de station invalide : ${station}"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }
[[ -r "$CREDENTIALS" ]] || { echo "UNKNOWN - ${CREDENTIALS} illisible"; exit $UNKNOWN; }
cle=$(sed -n 's/^MF_CLE=//p' "$CREDENTIALS")
[[ -n "$cle" ]] || { echo "UNKNOWN - MF_CLE absente de ${CREDENTIALS}"; exit $UNKNOWN; }

six=$(appel "station/infrahoraire-6m?id_station=${station}&format=json")
jq -e '.[0].validity_time' <<< "$six" &>/dev/null || { echo "UNKNOWN - Pas d'observation pour la station ${station} : $(jq -r '.description? // empty' <<< "$six" 2>/dev/null | head -c 150)"; exit $UNKNOWN; }
horaire=$(appel "station/horaire?id_station=${station}&format=json")
il_y_a_3h=$(appel "station/horaire?id_station=${station}&date=$(date -u -d '-3 hours' +%Y-%m-%dT%H:00:00Z)&format=json")

if [[ ! -s "$CACHE_STATIONS" || $(( $(date +%s) - $(stat -c %Y "$CACHE_STATIONS") )) -gt 2592000 ]]; then
    liste=$(appel "liste-stations")
    [[ "$liste" == Id_station* ]] && printf '%s\n' "$liste" > "${CACHE_STATIONS}.$$" && mv -f "${CACHE_STATIONS}.$$" "$CACHE_STATIONS"
fi
nom=$(awk -F';' -v s="$station" '$1 == s { print $3; exit }' "$CACHE_STATIONS" 2>/dev/null | sed 's/_/ /g; s/.*/\L&/; s/\b\(.\)/\u\1/g')
[[ -z "$nom" ]] && nom="station ${station}"

# heure<US>T<US>humidité<US>direction<US>vent<US>rafale 10 min<US>pluie 6 min<US>visibilité<US>pression mer
IFS=$'\x1f' read -r quand t u dd ff raf10 rr6 vv pmer <<< "$(jq -r '.[0] | [.validity_time, .t, .u, .dd, .ff, .raf10, .rr_per, .vv, .pmer] | map(. // "" | tostring) | join("\u001f")' <<< "$six")"
# heure<US>rafale de l'heure<US>direction rafale<US>pluie 1 h<US>T mini<US>T maxi
IFS=$'\x1f' read -r quand_h raf ddraf rr1 tn tx <<< "$(jq -r '.[0] | [.validity_time, .raf, .ddraf, .rr1, .tn, .tx] | map(. // "" | tostring) | join("\u001f")' <<< "$horaire" 2>/dev/null)"
pmer_3h=$(jq -r '.[0].pmer // empty' <<< "$il_y_a_3h" 2>/dev/null)

# Conversions : kelvins → °C, m/s → km/h, Pa → hPa, m → km
IFS=$'\x1f' read -r t_c tn_c tx_c ff_k raf_k pmer_h tendance vv_k <<< "$(awk -v t="$t" -v tn="$tn" -v tx="$tx" -v ff="$ff" -v r10="$raf10" -v r="$raf" -v p="$pmer" -v p3="$pmer_3h" -v vv="$vv" 'BEGIN {
    rafale = (r != "" && r + 0 > r10 + 0) ? r : r10
    printf "%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s",
        (t != "") ? sprintf("%.1f", t - 273.15) : "",
        (tn != "") ? sprintf("%.1f", tn - 273.15) : "",
        (tx != "") ? sprintf("%.1f", tx - 273.15) : "",
        (ff != "") ? sprintf("%.0f", ff * 3.6) : "",
        (rafale != "") ? sprintf("%.0f", rafale * 3.6) : "",
        (p != "") ? sprintf("%.1f", p / 100) : "",
        (p != "" && p3 != "") ? sprintf("%+.1f", (p - p3) / 100) : "",
        (vv != "") ? sprintf("%.0f", vv / 1000) : "" }')"
[[ -z "$t_c" ]] && { echo "UNKNOWN - Température absente de l'observation de ${nom}"; exit $UNKNOWN; }

etat=$OK
alertes=""
if [[ -n "$raf_k" ]]; then
    if (( raf_k >= seuil_critical )); then etat=$CRITICAL; alertes+="RAFALES ${raf_k} km/h / "
    elif (( raf_k >= seuil_warning )); then etat=$WARNING; alertes+="rafales ${raf_k} km/h / "
    fi
fi
if awk -v t="$t_c" -v g="$gel" 'BEGIN { exit !(t <= g) }'; then
    (( etat == OK )) && etat=$WARNING
    alertes+="GEL ${t_c} °C / "
fi

texte="${t_c} °C"
[[ -n "$tn_c" && -n "$tx_c" ]] && texte+=" (${tn_c} à ${tx_c} °C sur la dernière heure)"
[[ -n "$u" ]] && texte+=", humidité ${u} %"
[[ -n "$ff_k" ]] && texte+=", vent $(direction "$dd") ${ff_k} km/h"
[[ -n "$raf_k" ]] && texte+=", rafales ${raf_k} km/h"
if [[ -n "$rr1" ]] && awk -v r="$rr1" 'BEGIN { exit !(r > 0) }'; then
    texte+=", pluie ${rr1} mm en 1 h"
elif [[ -n "$rr6" ]] && awk -v r="$rr6" 'BEGIN { exit !(r > 0) }'; then
    texte+=", il pleut (${rr6} mm en 6 min)"
else
    texte+=", sec"
fi
if [[ -n "$pmer_h" ]]; then
    texte+=", pression ${pmer_h} hPa"
    if [[ -n "$tendance" ]]; then
        sens=$(awk -v d="$tendance" 'BEGIN { print (d <= -3) ? "en forte baisse" : (d < -1) ? "en baisse" : (d >= 3) ? "en forte hausse" : (d > 1) ? "en hausse" : "stable" }')
        texte+=" ${sens} (${tendance} en 3 h)"
    fi
fi
[[ -n "$vv_k" ]] && texte+=", visibilité ${vv_k} km"

case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
heure=$(TZ=Europe/Paris date -d "$quand" +%Hh%M)
perf="'temperature'=${t_c}C;;;;"
[[ -n "$u" ]] && perf+=" 'humidite'=${u}%;;;0;100"
[[ -n "$ff_k" ]] && perf+=" 'vent'=${ff_k}km/h;;;0;"
[[ -n "$raf_k" ]] && perf+=" 'rafale'=${raf_k}km/h;${seuil_warning};${seuil_critical};0;"
[[ -n "$rr1" ]] && perf+=" 'pluie_1h'=${rr1}mm;;;0;"
[[ -n "$pmer_h" ]] && perf+=" 'pression'=${pmer_h}hPa;;;;"
[[ -n "$vv_k" ]] && perf+=" 'visibilite'=${vv_k}km;;;0;"
echo "${l} - ${alertes}${nom} à ${heure} : ${texte} | ${perf}"
exit "$etat"
