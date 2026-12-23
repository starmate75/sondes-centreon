#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_indice_uv.sh
# Description : Indice UV maximal d'aujourd'hui et de demain en un point,
#               prévision officielle de Météo-France (modèle PHEALTH, paquet
#               UVQ, grille Europe 0,025° ; API Paquet Environnement en
#               GRIB2, clé dans /etc/centreon/meteofrance_credentials.conf),
#               avec nuages et par ciel clair. Échelle OMS : 3 modéré,
#               6 fort, 8 très fort, 11 extrême. Seuils sur le maximum des
#               deux jours, nuages compris.
#               Requiert grib_get (paquet libeccodes-tools).
#               Cache : /var/tmp/centreon_uv_<lat>_<lon> (par réseau, 3 h).
# Date        : 2026-12-23
# Version     : 1.3
# Usage       : ./check_indice_uv.sh [-l <lat,lon>] [-w <indice>] [-c <indice>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Domicile, alerte à UV fort (6), critique à très fort (8) :
#   ./check_indice_uv.sh -l 47.8725,-3.5547
#
#   Peau claire, alerte dès UV modéré :
#   ./check_indice_uv.sh -l 47.8725,-3.5547 -w 3 -c 6
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_indice_uv.sh -l "$_SERVICEPOSITION$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly API="https://public-api.meteofrance.fr/previnum/DPPaquetENVIRONNEMENT/v1/models/PHEALTH/grids/EURW1S40/packages/UVQ"
readonly CREDENTIALS="/etc/centreon/meteofrance_credentials.conf"
readonly DUREE_CACHE=10800
export LC_ALL=C

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    echo "Usage : $(basename "$0") [-l <lat,lon>] [-w <indice>] [-c <indice>] [-t <timeout>]"
    echo ""
    echo "  -l  Position, latitude,longitude (défaut: 47.8725,-3.5547)"
    echo "  -w  Indice UV WARNING (défaut: 6, fort)"
    echo "  -c  Indice UV CRITICAL (défaut: 8, très fort)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 60)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Indice → niveau OMS
niveau() {
    awk -v i="$1" 'BEGIN { print (i < 3) ? "faible" : (i < 6) ? "modéré" : (i < 8) ? "fort" : (i < 11) ? "très fort" : "extrême" }'
}

position="47.8725,-3.5547"
seuil_warning=6
seuil_critical=8
timeout=60

while getopts "l:w:c:t:h" opt; do
    case $opt in
        l) position="${OPTARG:-$position}" ;;
        w) seuil_warning="${OPTARG:-$seuil_warning}" ;;
        c) seuil_critical="${OPTARG:-$seuil_critical}" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$position" =~ ^(-?[0-9.]+),(-?[0-9.]+)$ ]] || { echo "UNKNOWN - Position invalide (-l latitude,longitude)"; exit $UNKNOWN; }
latitude=${BASH_REMATCH[1]}
longitude=${BASH_REMATCH[2]}
command -v grib_get &>/dev/null || { echo "UNKNOWN - grib_get est requis (paquet libeccodes-tools)"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }
[[ -r "$CREDENTIALS" ]] || { echo "UNKNOWN - ${CREDENTIALS} illisible"; exit $UNKNOWN; }
cle=$(sed -n 's/^MF_CLE=//p' "$CREDENTIALS")
[[ -n "$cle" ]] || { echo "UNKNOWN - MF_CLE absente de ${CREDENTIALS}"; exit $UNKNOWN; }

# Le cache garde les seules valeurs au point (date de validité<US>indice<US>indice ciel clair), pas le GRIB
cache="/var/tmp/centreon_uv_${latitude}_${longitude}"
if [[ ! -s "$cache" || $(( $(date +%s) - $(stat -c %Y "$cache") )) -gt $DUREE_CACHE ]]; then
    reseau=$(curl -s --max-time 20 --config <(option_curl header "apikey: ${cle}") "$API" 2>/dev/null \
        | jq -r '[.links[]?.href | capture("referencetime=(?<r>[^&]+)").r] | last // empty' 2>/dev/null)
    if [[ -n "$reseau" ]]; then
        grib=$(mktemp /var/tmp/centreon_uv_XXXXXX.grib) || { echo "UNKNOWN - Impossible d'écrire dans /var/tmp"; exit $UNKNOWN; }
        trap 'rm -f "$grib" "${cache}.$$"' EXIT
        if curl -s --max-time "$timeout" -f --config <(option_curl header "apikey: ${cle}") "${API}/productPHEALTH?referencetime=${reseau}&time=001H051H&format=grib2" -o "$grib" 2>/dev/null; then
            # dataDate + 1 jour de validité : le maximum journalier est daté du lendemain 00 UTC
            grib_get -l "${latitude},${longitude},1" -p shortName,validityDate "$grib" 2>/dev/null \
                | awk '{ if ($1 == "uvi") u[$2] = $3; else if ($1 == "uviucs") c[$2] = $3 }
                       END { for (d in u) printf "%s\037%.1f\037%.1f\n", d, u[d], c[d] }' | sort > "${cache}.$$"
            [[ -s "${cache}.$$" ]] && mv -f "${cache}.$$" "$cache"
            rm -f "${cache}.$$"
        fi
        rm -f "$grib"
    fi
fi
[[ -s "$cache" ]] || { echo "UNKNOWN - Paquet UV Météo-France indisponible, ou point hors de la grille Europe (37.5 à 55.4 N, 12 W à 16 E)"; exit $UNKNOWN; }

# Validité AAAAMMJJ 00 UTC = maximum de la veille
aujourdhui=$(date -d tomorrow +%Y%m%d)
demain=$(date -d '+2 days' +%Y%m%d)
IFS=$'\x1f' read -r _ uv_j ciel_j <<< "$(/usr/bin/grep "^${aujourdhui}" "$cache")"
IFS=$'\x1f' read -r _ uv_d ciel_d <<< "$(/usr/bin/grep "^${demain}" "$cache")"
[[ -n "$uv_j" || -n "$uv_d" ]] || { echo "UNKNOWN - Aucune prévision UV pour aujourd'hui ni demain dans le dernier réseau"; exit $UNKNOWN; }

max=$(awk -v a="${uv_j:-0}" -v b="${uv_d:-0}" 'BEGIN { print (a > b) ? a : b }')
etat=$OK
awk -v m="$max" -v c="$seuil_critical" 'BEGIN { exit !(m >= c) }' && etat=$CRITICAL \
    || { awk -v m="$max" -v w="$seuil_warning" 'BEGIN { exit !(m >= w) }' && etat=$WARNING; }
case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
texte=""
[[ -n "$uv_j" ]] && texte="aujourd'hui ${uv_j} ($(niveau "$uv_j")), ${ciel_j} par ciel clair"
[[ -n "$uv_d" ]] && texte+="${texte:+ / }demain ${uv_d} ($(niveau "$uv_d")), ${ciel_d} par ciel clair"
perf="'uv_aujourdhui'=${uv_j:-0};${seuil_warning};${seuil_critical};0; 'uv_demain'=${uv_d:-0};${seuil_warning};${seuil_critical};0;"
echo "${l} - Indice UV maximal Météo-France : ${texte} | ${perf}"
exit "$etat"
