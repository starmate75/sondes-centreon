#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_pluie_imminente.sh
# Description : Pluie des prochaines heures au quart d'heure près, en un
#               point, d'après AROME-PI (prévision immédiate de Météo-France,
#               maille 1,3 km, nouveau run chaque heure ; API AROME-PI en
#               WCS, clé dans /etc/centreon/meteofrance_credentials.conf).
#               Heure de début et de fin de la pluie, cumul, intensité
#               maximale. Seuils sur l'intensité maximale en mm/h (cumul du
#               quart d'heure × 4) : fortes pluies, orage.
#               Une requête par quart d'heure (quota de l'API : 50 par
#               minute) : -H 3 en fait 12, en 4 requêtes parallèles.
# Date        : 2026-12-23
# Version     : 1.3
# Usage       : ./check_pluie_imminente.sh [-l <lat,lon>] [-H <heures>] [-w <mm/h>] [-c <mm/h>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Domicile, 3 prochaines heures, alerte à 8 mm/h, critique à 25 mm/h :
#   ./check_pluie_imminente.sh -l 47.8725,-3.5547
#
#   Pluie dans l'heure seulement, alerte dès la bruine :
#   ./check_pluie_imminente.sh -l 47.8725,-3.5547 -H 1 -w 0.2
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_pluie_imminente.sh -l "$_SERVICEPOSITION$" -H "$_SERVICEHORIZON$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly API="https://public-api.meteofrance.fr/public/aromepi/1.0/wcs/MF-NWP-HIGHRES-AROMEPI-001-FRANCE-WCS"
readonly CHAMP="TOTAL_PRECIPITATION__GROUND_OR_WATER_SURFACE"
readonly CREDENTIALS="/etc/centreon/meteofrance_credentials.conf"
export LC_ALL=C

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    echo "Usage : $(basename "$0") [-l <lat,lon>] [-H <heures>] [-w <mm/h>] [-c <mm/h>] [-t <timeout>]"
    echo ""
    echo "  -l  Position, latitude,longitude (défaut: 47.8725,-3.5547)"
    echo "  -H  Horizon en heures, 1 à 6 (défaut: 3)"
    echo "  -w  Intensité WARNING en mm/h (défaut: 8, forte pluie)"
    echo "  -c  Intensité CRITICAL en mm/h (défaut: 25, pluie orageuse)"
    echo "  -t  Timeout de chaque appel HTTP en secondes (défaut: 15)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}
# Fin du temps accordé à l'ensemble des appels (Centreon coupe la sonde à 60 s)
ECHEANCE=$(( $(date +%s) + 50 ))

# Cumul du quart d'heure finissant à l'instant $2 (époque) du run $1 (époque), ou rien
cumul_quart() {
    local run=$1 fin=$2
    local reste=$(( ECHEANCE - $(date +%s) ))
    (( reste > timeout )) && reste=$timeout
    (( reste < 1 )) && return
    curl -s --max-time "$reste" --config <(option_curl header "apikey: ${cle}") \
        "${API}/GetCoverage?service=WCS&version=2.0.1&coverageid=${CHAMP}___$(date -u -d "@${run}" +%Y-%m-%dT%H.%M.%SZ)_PT15M&subset=lat(${latitude})&subset=long(${longitude})&subset=time($(date -u -d "@${fin}" +%Y-%m-%dT%H:%M:%SZ))&format=image/tiff" 2>/dev/null \
        | sed -n '/<gml:tupleList>/,/<\/gml:tupleList>/p' | /usr/bin/grep -oE '^ *-?[0-9.]+(e-?[0-9]+)? *$' | tr -d ' '
}

position="47.8725,-3.5547"
horizon=3
seuil_warning=8
seuil_critical=25
timeout=15

while getopts "l:H:w:c:t:h" opt; do
    case $opt in
        l) position="${OPTARG:-$position}" ;;
        H) horizon="${OPTARG:-$horizon}" ;;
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
[[ "$horizon" =~ ^[1-6]$ ]] || { echo "UNKNOWN - Horizon invalide (1 à 6 heures)"; exit $UNKNOWN; }
[[ -r "$CREDENTIALS" ]] || { echo "UNKNOWN - ${CREDENTIALS} illisible"; exit $UNKNOWN; }
cle=$(sed -n 's/^MF_CLE=//p' "$CREDENTIALS")
[[ -n "$cle" ]] || { echo "UNKNOWN - MF_CLE absente de ${CREDENTIALS}"; exit $UNKNOWN; }

# Dernier run disponible : publié environ une heure après son heure nominale
maintenant=$(date +%s)
heure_pleine=$(( maintenant / 3600 * 3600 ))
run=""
for retard in 1 2 3; do
    candidat=$(( heure_pleine - retard * 3600 ))
    [[ -n "$(cumul_quart "$candidat" $(( candidat + 900 )))" ]] && { run=$candidat; break; }
done
[[ -n "$run" ]] || { echo "UNKNOWN - Aucun run AROME-PI des 3 dernières heures n'est disponible"; exit $UNKNOWN; }

# Quarts d'heure à venir : du premier qui finit après maintenant jusqu'à l'horizon (6 h de run au plus)
premier=$(( (maintenant / 900 + 1) * 900 ))
dernier=$(( (maintenant + horizon * 3600) / 900 * 900 ))
(( dernier > run + 21600 )) && dernier=$(( run + 21600 ))
export -f cumul_quart option_curl
export API CHAMP cle latitude longitude timeout ECHEANCE
serie=$(for (( q = premier; q <= dernier; q += 900 )); do echo "$q"; done \
    | xargs -P 4 -I{} bash -c 'v=$(cumul_quart '"$run"' {}); echo "{} ${v:-NA}"' | sort -n)
manquants=$(/usr/bin/grep -c ' NA$' <<< "$serie")
(( manquants * 2 > $(wc -l <<< "$serie") )) && { echo "UNKNOWN - AROME-PI : ${manquants} quarts d'heure sans réponse sur $(wc -l <<< "$serie")"; exit $UNKNOWN; }

# début<US>fin<US>cumul<US>intensité max mm/h<US>heure du max<US>pluie en cours
IFS=$'\x1f' read -r debut fin cumul intensite quand_max en_cours <<< "$(awk -v p="$premier" '
    $2 != "NA" && $2 + 0 >= 0.05 { if (!d) d = $1 - 900; f = $1; c += $2; if ($2 * 4 > m) { m = $2 * 4; q = $1 - 900 } }
    END { printf "%s\037%s\037%.1f\037%.1f\037%s\037%d", d, f, c, m, q, (d == p - 900) }' <<< "$serie")"

h() { TZ=Europe/Paris date -d "@$1" +%Hh%M; }
etat=$OK
if [[ -z "$debut" ]]; then
    texte="Pas de pluie prévue d'ici $(h "$dernier")"
else
    awk -v i="$intensite" -v c="$seuil_critical" 'BEGIN { exit !(i >= c) }' && etat=$CRITICAL \
        || { awk -v i="$intensite" -v w="$seuil_warning" 'BEGIN { exit !(i >= w) }' && etat=$WARNING; }
    if (( en_cours )); then texte="Pluie en cours"; else texte="Pluie à partir de $(h "$debut")"; fi
    if (( fin < dernier )); then texte+=" jusqu'à $(h "$fin")"; else texte+=" et au-delà de $(h "$dernier")"; fi
    texte+=" : ${cumul} mm, jusqu'à ${intensite} mm/h vers $(h "$quand_max")"
    (( etat == CRITICAL )) && texte+=" (PLUIE TRÈS FORTE)"
    (( etat == WARNING )) && texte+=" (forte pluie)"
fi
case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
echo "${l} - ${texte} (AROME-PI de $(h "$run")) | 'cumul'=${cumul}mm;;;0; 'intensite_max'=${intensite}mm/h;${seuil_warning};${seuil_critical};0;"
TZ=Europe/Paris awk '{ printf "%s %s\n", strftime("%Hh%M", $1 - 900), ($2 == "NA") ? "?" : sprintf("%.1f mm", $2) }' <<< "$serie" | paste -sd',' | sed 's/,/ \/ /g'
exit "$etat"
