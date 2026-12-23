#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bilan_hydrique.sh
# Description : Faut-il arroser le jardin ? Bilan hydrique des -j derniers
#               jours complets : pluie tombée moins évapotranspiration de
#               référence (ET0 FAO-56, celle d'un gazon bien alimenté), plus
#               l'humidité du sol en surface et dans la zone racinaire.
#               Pluie : celle mesurée au pluviomètre Météo-France -s (API
#               Données climatologiques, quotidien, clé dans
#               /etc/centreon/meteofrance_credentials.conf) ; un jour non
#               encore publié, ou toute la période si l'API ne répond pas,
#               prend la pluie du modèle et la sortie le signale.
#               ET0, humidité du sol et prévision : Open-Meteo, sans clé.
#               Cache : /var/tmp/centreon_dpclim_<station>.csv (6 h).
#               WARNING 30 jours avant l'expiration de la clé.
#               L'alerte porte sur le seul déficit constaté (évaporation -
#               pluie tombée, en mm) : la pluie prévue sur 2 jours est
#               affichée mais ne lève jamais l'alerte, une prévision de
#               pluie n'étant pas une pluie tombée.
# Date        : 2026-12-23
# Version     : 1.5
# Usage       : ./check_bilan_hydrique.sh -l <lat,lon> [-s <station>] [-j <jours>] [-w <mm>] [-c <mm>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Domicile, bilan sur 7 jours :
#   ./check_bilan_hydrique.sh -l 47.8725,-3.5547
#
#   Pluie du pluviomètre de Plouay plutôt que Lorient-Lann Bihoué :
#   ./check_bilan_hydrique.sh -l 47.8725,-3.5547 -s 56166005
#
#   Potager exigeant, bilan sur 5 jours, alerte dès 10 mm de déficit :
#   ./check_bilan_hydrique.sh -l 47.8725,-3.5547 -j 5 -w 10 -c 20
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_bilan_hydrique.sh -l "$_SERVICEPOSITION$" -s "$_SERVICESTATION$" -j "$_SERVICEJOURS$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly API_MF="https://public-api.meteofrance.fr/public/DPClim/v1"
readonly CREDENTIALS="/etc/centreon/meteofrance_credentials.conf"
readonly DUREE_CACHE=21600
export LC_ALL=C

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

# Temps accordé au prochain appel : -t au plus, 50 s pour l'ensemble (Centreon coupe à 60 s)
reste() {
    local r=$(( 50 - SECONDS ))
    (( r > timeout )) && r=$timeout
    (( r < 1 )) && r=1
    echo "$r"
}

afficher_aide() {
    echo "Usage : $(basename "$0") -l <lat,lon> [-s <station>] [-j <jours>] [-w <mm>] [-c <mm>] [-t <timeout>]"
    echo ""
    echo "  -l  Position du jardin, latitude,longitude (obligatoire)"
    echo "  -s  Pluviomètre Météo-France (défaut: 56185001, Lorient-Lann Bihoué)"
    echo "  -j  Nombre de jours complets du bilan (défaut: 7)"
    echo "  -w  Déficit WARNING en mm (défaut: 15)"
    echo "  -c  Déficit CRITICAL en mm (défaut: 30)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

position=""
station=56185001
jours=7
seuil_warning=15
seuil_critical=30
timeout=20

while getopts "l:s:j:w:c:t:h" opt; do
    case $opt in
        l) position="$OPTARG" ;;
        s) station="${OPTARG:-$station}" ;;
        j) jours="${OPTARG:-$jours}" ;;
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
[[ "$jours" =~ ^[0-9]+$ ]] && (( jours >= 1 && jours <= 30 )) || { echo "UNKNOWN - Nombre de jours invalide (1 à 30)"; exit $UNKNOWN; }
[[ "$station" =~ ^[0-9]{8}$ ]] || { echo "UNKNOWN - Identifiant de station invalide : ${station}"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

# Pluie quotidienne mesurée (AAAAMMJJ;mm) des -j derniers jours, via une commande asynchrone
pluie_mesuree() {
    local cache="/var/tmp/centreon_dpclim_${station}.csv" debut fin id code i csv
    if [[ -s "$cache" && $(( $(date +%s) - $(stat -c %Y "$cache") )) -le $DUREE_CACHE ]] \
        && /usr/bin/grep -q "^$(date -d "-${jours} days" +%Y%m%d);" "$cache"; then
        cat "$cache"; return
    fi
    [[ -n "$cle" ]] || return
    debut=$(date -u -d "-${jours} days" +%Y-%m-%dT00:00:00Z)
    fin=$(date -u +%Y-%m-%dT00:00:00Z)
    id=$(curl -s --max-time "$(reste)" --config <(option_curl header "apikey: ${cle}") "${API_MF}/commande-station/quotidienne?id-station=${station}&date-deb-periode=${debut}&date-fin-periode=${fin}" 2>/dev/null | jq -r '.elaboreProduitAvecDemandeResponse.return // empty' 2>/dev/null)
    [[ -n "$id" ]] || return
    for i in 1 2 3 4 5; do
        (( SECONDS < 28 )) || return
        csv=$(curl -s --max-time "$(reste)" -w '\n%{http_code}' --config <(option_curl header "apikey: ${cle}") "${API_MF}/commande/fichier?id-cmde=${id}" 2>/dev/null)
        code=${csv##*$'\n'}
        [[ "$code" == 20[01] ]] && break
        csv=""; sleep 3
    done
    [[ "${csv%$'\n'*}" == POSTE\;* ]] || return
    awk -F';' 'NR > 1 && $3 != "" { gsub(",", ".", $3); print $2 ";" $3 }' <<< "${csv%$'\n'*}" > "${cache}.$$" && mv -f "${cache}.$$" "$cache"
    cat "$cache"
}

cle=""
[[ -r "$CREDENTIALS" ]] && cle=$(sed -n 's/^MF_CLE=//p' "$CREDENTIALS")
mesures=$(pluie_mesuree)
expiration=""
[[ -n "$cle" ]] && expiration=$(cut -d. -f2 <<< "$cle" | base64 -d 2>/dev/null | jq -r '.exp // empty' 2>/dev/null)

json=$(curl -s --max-time "$(reste)" "${API}?latitude=${latitude}&longitude=${longitude}&daily=precipitation_sum,et0_fao_evapotranspiration&current=soil_moisture_0_to_1cm,soil_moisture_9_to_27cm&past_days=${jours}&forecast_days=2&timezone=Europe%2FParis" 2>/dev/null)
code=$?
[[ $code -ne 0 || -z "$json" ]] && { echo "UNKNOWN - API Open-Meteo injoignable (curl exit ${code})"; exit $UNKNOWN; }
jq -e '.daily.time' <<< "$json" &>/dev/null || { echo "UNKNOWN - Réponse illisible : $(jq -r '.reason // "JSON invalide"' <<< "$json" 2>/dev/null)"; exit $UNKNOWN; }

# Les -j premiers jours sont passés et complets, les 2 derniers sont aujourd'hui et demain
# date<US>pluie modèle<US>ET0 par jour passé, puis pluie prévue<US>sol surface<US>sol racines
jours_om=$(jq -r --argjson j "$jours" '.daily as $d | range(0; $j) | [($d.time[.] | gsub("-"; "")), ($d.precipitation_sum[.] // ""), ($d.et0_fao_evapotranspiration[.] // "")] | map(tostring) | join("\u001f")' <<< "$json")
IFS=$'\x1f' read -r pluie_prevue sol_surface sol_racines <<< "$(jq -r --argjson j "$jours" '[([.daily.precipitation_sum[$j:][] // 0] | add // 0), (.current.soil_moisture_0_to_1cm // ""), (.current.soil_moisture_9_to_27cm // "")] | map(tostring) | join("\u001f")' <<< "$json")"

# pluie<US>ET0<US>jours mesurés<US>jours manquants
IFS=$'\x1f' read -r pluie et0 mesures_ok manquants <<< "$(awk -F'\037' -v j="$jours" '
    FNR == NR { split($0, m, ";"); M[m[1]] = m[2]; next }
    $3 == "" { next }
    $1 in M { p += M[$1]; e += $3; n++; ok++; next }
    $2 != "" { p += $2; e += $3; n++ }
    END { printf "%.1f\037%.1f\037%d\037%d", p, e, ok, j - n }' <(printf '%s\n' "$mesures") - <<< "$jours_om")"
(( manquants >= jours )) && { echo "UNKNOWN - Aucun jour complet de pluie et d'évaporation sur ${jours} jours"; exit $UNKNOWN; }

# déficit<US>état<US>pluie<US>ET0<US>pluie prévue
IFS=$'\x1f' read -r deficit etat pluie et0 pluie_prevue <<< "$(awk -v p="$pluie" -v e="$et0" -v f="$pluie_prevue" -v w="$seuil_warning" -v c="$seuil_critical" 'BEGIN {
    d = e - p
    s = (d >= c) ? 2 : (d >= w) ? 1 : 0
    printf "%.1f\037%d\037%.1f\037%.1f\037%.1f", d, s, p, e, f }')"

sol=""
[[ -n "$sol_racines" ]] && sol=$(awk -v s="$sol_surface" -v r="$sol_racines" 'BEGIN { printf " / sol à %.0f %% d%seau en surface, %.0f %% entre 9 et 27 cm", s * 100, "\047", r * 100 }')
if (( mesures_ok == jours - manquants )); then
    source_pluie="mesurée à ${station}"
elif (( mesures_ok > 0 )); then
    source_pluie="mesurée à ${station} sur ${mesures_ok} jour(s), modèle sinon"
else
    source_pluie="du modèle, pluviomètre ${station} indisponible"
fi
bilan="pluie ${pluie} mm (${source_pluie}), évaporation ${et0} mm"
if awk -v d="$deficit" 'BEGIN { exit !(d > 0) }'; then
    bilan+=", déficit ${deficit} mm"
else
    bilan+=", excédent ${deficit#-} mm"
fi
[[ "$manquants" != 0 ]] && bilan+=" (${manquants} jour(s) sans donnée)"

alerte_cle=""
if [[ -z "$cle" ]]; then
    alerte_cle=" / clé Météo-France absente de ${CREDENTIALS}"
elif [[ -n "$expiration" ]] && (( expiration - $(date +%s) < 30 * 86400 )); then
    alerte_cle=" / clé Météo-France expire le $(date -d "@${expiration}" +%d/%m/%Y)"
    (( etat == OK )) && etat=$WARNING
fi

case $etat in
    2) l="CRITICAL"; verdict="Arroser le jardin, sol très sec" ;;
    1) l="WARNING"; verdict="Arroser le jardin" ;;
    *) l="OK"; verdict="Pas besoin d'arroser" ;;
esac
[[ $etat -eq $WARNING && -n "$alerte_cle" ]] && awk -v d="$deficit" -v w="$seuil_warning" 'BEGIN { exit (d >= w) }' && verdict="Pas besoin d'arroser"
echo "${l} - ${verdict} — bilan sur ${jours} jours : ${bilan} / pluie prévue ${pluie_prevue} mm aujourd'hui et demain (non comptée)${sol}${alerte_cle} | 'deficit'=${deficit}mm;${seuil_warning};${seuil_critical};; 'pluie'=${pluie}mm;;;0; 'evapotranspiration'=${et0}mm;;;0; 'pluie_prevue'=${pluie_prevue}mm;;;0; 'sol_racines'=$(awk -v r="${sol_racines:-0}" 'BEGIN { printf "%.0f", r * 100 }')%;;;0;100"
exit "$etat"
