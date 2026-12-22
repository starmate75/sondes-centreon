#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nappe_phreatique.sh
# Description : Niveau de la nappe phréatique mesuré par un piézomètre du
#               réseau BRGM (Hub'Eau, sans clé), comparé aux années
#               précédentes à la même saison : pour chaque année de la
#               chronique, niveau moyen à ±15 jours de la date du jour, puis
#               rang de l'année en cours parmi elles (0 % = plus bas jamais
#               mesuré à cette saison, 100 % = plus haut). Classes : très bas
#               (≤ 10 %), bas (≤ 20 %), modérément bas (≤ 40 %), normal,
#               modérément haut (> 60 %), haut (> 80 %), très haut (> 90 %).
#               -w/-c alertent sur un rang bas (sécheresse), -W/-C, facultatifs,
#               sur un rang haut (remontée de nappe).
#               Sans -S, prend le piézomètre actif le plus proche de -l.
#               La chronique complète est mise en cache un jour. Les
#               profondeurs sont notées en négatif (-24.73 m = 24,73 m sous le
#               sol) pour ne pas être lues comme des hauteurs.
# Date        : 2026-12-22
# Version     : 1.9
# Usage       : ./check_nappe_phreatique.sh {-S <code BSS> | -l <lat,lon>} [-w <%>] [-c <%>] [-W <%>] [-C <%>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Piézomètre de Saint-Éloi à Guilligomarc'h (nappe de la Laïta) :
#   ./check_nappe_phreatique.sh -S 03486X0022/PZ
#
#   Piézomètre actif le plus proche de Quimperlé :
#   ./check_nappe_phreatique.sh -l 47.8725,-3.5547
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_nappe_phreatique.sh -S "$_SERVICESTATION$" -l "$_HOSTPOSITION$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$" -W "$_SERVICEWARNINGHAUT$" -C "$_SERVICECRITICALHAUT$"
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
readonly API="https://hubeau.eaufrance.fr/api/v1/niveaux_nappes"
readonly CACHE_DIR="/var/tmp"
export LC_ALL=C

afficher_aide() {
    echo "Usage : $(basename "$0") {-S <code BSS> | -l <lat,lon>} [-w <%>] [-c <%>] [-W <%>] [-C <%>] [-t <timeout>]"
    echo ""
    echo "  -S  Code BSS du piézomètre (ex. 03486X0022/PZ)"
    echo "  -l  Position latitude,longitude : piézomètre actif le plus proche si -S est vide"
    echo "  -w  Rang WARNING, alerte si le niveau est au rang -w % ou moins (défaut: 20)"
    echo "  -c  Rang CRITICAL, critique au rang -c % ou moins (défaut: 10)"
    echo "  -W  Rang WARNING haut, alerte au rang -W % ou plus (défaut: aucun)"
    echo "  -C  Rang CRITICAL haut, critique au rang -C % ou plus (défaut: aucun)"
    echo "  -t  Budget total des appels HTTP en secondes (défaut: 50 ; le moteur tue la sonde à 60)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

station=""
position=""
seuil_warning=20
seuil_critical=10
seuil_warning_haut=""
seuil_critical_haut=""
timeout=50

while getopts "S:l:w:c:W:C:t:h" opt; do
    case $opt in
        S) station="$OPTARG" ;;
        l) position="$OPTARG" ;;
        w) seuil_warning="${OPTARG:-$seuil_warning}" ;;
        c) seuil_critical="${OPTARG:-$seuil_critical}" ;;
        W) seuil_warning_haut="$OPTARG" ;;
        C) seuil_critical_haut="$OPTARG" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

# Budget global partagé par tous les appels HTTP : le moteur tue la sonde à
# 60 s (service_check_timeout), elle doit sortir en UNKNOWN explicite avant
[[ "$timeout" =~ ^[0-9]+$ && $timeout -gt 0 ]] || { echo "UNKNOWN - Timeout invalide (-t en secondes)"; exit $UNKNOWN; }
readonly ECHEANCE=$(( SECONDS + timeout ))

# Secondes restantes avant l'échéance (1 au minimum, pour que curl échoue proprement)
reste() {
    local r=$(( ECHEANCE - SECONDS ))
    (( r < 1 )) && r=1
    echo "$r"
}

command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

if [[ -z "$station" ]]; then
    [[ "$position" =~ ^(-?[0-9.]+),(-?[0-9.]+)$ ]] || { echo "UNKNOWN - Ni piézomètre (-S) ni position valide (-l latitude,longitude)"; exit $UNKNOWN; }
    latitude=${BASH_REMATCH[1]}
    longitude=${BASH_REMATCH[2]}
    bbox=$(awk -v la="$latitude" -v lo="$longitude" 'BEGIN { printf "%.4f,%.4f,%.4f,%.4f", lo - 0.4, la - 0.3, lo + 0.4, la + 0.3 }')
    station=$(curl -s --max-time "$(reste)" "${API}/stations?bbox=${bbox}&size=200&format=json" 2>/dev/null | jq -r --argjson la "$latitude" --argjson lo "$longitude" --arg depuis "$(date -d '-30 days' +%F)" '
        [.data[] | select(.date_fin_mesure != null and .date_fin_mesure >= $depuis and .nb_mesures_piezo > 3650)
         | . + {d: (((.y - $la) * 111) as $a | ((.x - $lo) * 111 * ($la * 3.14159 / 180 | cos)) as $b | ($a * $a + $b * $b))}]
        | sort_by(.d) | first.code_bss // empty' 2>/dev/null)
    [[ -z "$station" ]] && { echo "UNKNOWN - Aucun piézomètre actif avec au moins 10 ans de mesures à moins de ~30 km"; exit $UNKNOWN; }
fi

# Commune du piézomètre, gardée en cache : Hub'Eau ne répond pas toujours
cache_nom="${CACHE_DIR}/centreon_nappe_${station//\//_}.nom"
nom=$(cat "$cache_nom" 2>/dev/null)
if [[ -z "$nom" ]]; then
    nom=$(curl -s --max-time "$(reste)" -G "${API}/stations" --data-urlencode "code_bss=${station}" -d format=json 2>/dev/null | jq -r '.data[0].nom_commune // empty' 2>/dev/null)
    [[ -z "$nom" ]] && { echo "UNKNOWN - Piézomètre ${station} inconnu de Hub'Eau ou API injoignable"; exit $UNKNOWN; }
    echo "$nom" > "$cache_nom" 2>/dev/null
fi

# Chronique complète (une mesure par jour depuis l'ouverture), rafraîchie une
# fois par jour : ~1 Mo pour 30 ans, inutile de la retélécharger à chaque check
cache="${CACHE_DIR}/centreon_nappe_${station//\//_}.json"
if [[ ! -s "$cache" || $(( $(date +%s) - $(stat -c %Y "$cache") )) -gt 86400 ]]; then
    tmp=$(mktemp "${cache}.XXXXXX") || { echo "UNKNOWN - Impossible d'écrire dans ${CACHE_DIR}"; exit $UNKNOWN; }
    trap 'rm -f "$tmp"' EXIT
    if curl -s --max-time "$(reste)" -G "${API}/chroniques" --data-urlencode "code_bss=${station}" -d size=20000 -d fields=date_mesure,profondeur_nappe -d sort=asc -o "$tmp" 2>/dev/null \
       && jq -e '.data | length > 365' "$tmp" &>/dev/null; then
        mv -f "$tmp" "$cache"
    else
        rm -f "$tmp"
    fi
fi
[[ -s "$cache" ]] || { echo "UNKNOWN - Chronique du piézomètre ${station} indisponible (Hub'Eau)"; exit $UNKNOWN; }

# Mesure la plus récente entre le temps réel (plusieurs par jour) et la
# chronique journalière : le flux temps réel peut se figer plusieurs jours
# alors que la chronique continue d'être alimentée
recent=$(curl -s --max-time "$(reste)" -G "${API}/chroniques_tr" --data-urlencode "code_bss=${station}" -d size=500 -d sort=desc -d fields=date_mesure,profondeur_nappe 2>/dev/null)
# profondeur<US>date<US>profondeur il y a 7 jours
IFS=$'\x1f' read -r profondeur date_mesure profondeur_7j <<< "$(jq -r --slurpfile c "$cache" --arg il7j "$(date -u -d '-7 days' +%FT%T)" '
    [.data[]? | select(.profondeur_nappe != null)] as $tr
    | [$c[0].data[] | select(.profondeur_nappe != null)] as $ch
    | (if ($tr | length) > 0 and $tr[0].date_mesure >= $ch[-1].date_mesure then {p: $tr[0].profondeur_nappe, d: $tr[0].date_mesure} else {p: $ch[-1].profondeur_nappe, d: $ch[-1].date_mesure} end) as $act
    | (([$tr[] | select(.date_mesure <= $il7j)] | first.profondeur_nappe) // ([$ch[] | select(.date_mesure <= $il7j[0:10])] | last.profondeur_nappe) // "") as $avant
    | [($act.p * 100 | round / 100), $act.d, $avant] | map(tostring) | join("\u001f")' <<< "${recent:-{\}}" 2>/dev/null)"
[[ -z "$profondeur" || "$profondeur" == "null" ]] && { echo "UNKNOWN - Aucune mesure récente pour le piézomètre ${station}"; exit $UNKNOWN; }

age=$(( ( $(date +%s) - $(TZ=UTC date -d "${date_mesure%Z}" +%s 2>/dev/null || date +%s) ) / 86400 ))
(( age > 30 )) && { echo "UNKNOWN - Dernière mesure du piézomètre ${station} vieille de ${age} jours (${date_mesure:0:10})"; exit $UNKNOWN; }

# Rang de saison : moyenne de chaque année passée à ±15 jours du jour de
# l'année, puis part des années où la nappe était PLUS BASSE (plus profonde)
# qu'aujourd'hui ; records absolus = mesures la plus profonde et la moins
# profonde de toute la chronique, avec leur date
# TZ=UTC : jq 1.6 (Debian 12) décale les dates d'une heure en heure d'été
IFS=$'\x1f' read -r rang nb_annees mediane date_min prof_min date_max prof_max <<< "$(TZ=UTC jq -r --argjson actuel "$profondeur" --arg date_actuelle "$(date -d "${date_mesure%Z}Z" +%F)" --argjson p "$profondeur" --argjson j "$(( 10#$(date +%j) ))" --arg an "$(date +%Y)" '
    ([.data[] | select(.profondeur_nappe != null) | {d: .date_mesure, p: .profondeur_nappe}] + [{d: $date_actuelle, p: $actuel}]) as $tout
    | ($tout | max_by(.p)) as $sec | ($tout | min_by(.p)) as $hum
    | [.data[] | select(.profondeur_nappe != null and .date_mesure[0:4] != $an)
     | {a: .date_mesure[0:4], d: .date_mesure, j: (.date_mesure | strptime("%Y-%m-%d") | mktime | strftime("%j") | tonumber), p: .profondeur_nappe}
     | select(((.j - $j + 365) % 365) <= 15 or (($j - .j + 365) % 365) <= 15)]
    | group_by(.a) | map(select(length >= 5) | {a: .[0].a, p: (map(.p) | add / length)}) as $ans
    | ($ans | map(.p) | sort) as $v
    | if ($v | length) < 5 then "" else
      [(100 * ([$v[] | select(. > $p)] | length) / ($v | length) | floor), ($v | length),
       ($v[($v | length / 2 | floor)] * 100 | round / 100), ($sec.d | split("-") | "\(.[2])/\(.[1])/\(.[0])"), ($sec.p * 100 | round / 100),
       ($hum.d | split("-") | "\(.[2])/\(.[1])/\(.[0])"), ($hum.p * 100 | round / 100)] | map(tostring) | join("\u001f") end' "$cache" 2>/dev/null)"
[[ -z "$rang" ]] && { echo "UNKNOWN - Historique du piézomètre ${station} trop court pour comparer à la saison (moins de 5 ans)"; exit $UNKNOWN; }

classe=$(awk -v r="$rang" 'BEGIN {
    if (r <= 10) print "très bas"; else if (r <= 20) print "bas"; else if (r <= 40) print "modérément bas"
    else if (r <= 60) print "normal"; else if (r <= 80) print "modérément haut"; else if (r <= 90) print "haut"; else print "très haut" }')
record="records absolus : plus bas -${prof_min} m le ${date_min}, plus haut -${prof_max} m le ${date_max}"
(( rang == 0 )) && record="plus bas jamais mesuré à cette saison sur ${nb_annees} ans — ${record}"
evolution=""
if [[ -n "$profondeur_7j" ]]; then
    # Profondeur qui augmente = nappe qui baisse
    evolution=$(awk -v a="$profondeur" -v b="$profondeur_7j" 'BEGIN { d = b - a; if (d > -0.005 && d < 0.005) print " — stable sur 7 jours"; else printf " — %s de %.2f m en 7 jours", (d > 0 ? "hausse" : "baisse"), (d > 0 ? d : -d) }')
fi

etat=$(awk -v r="$rang" -v w="$seuil_warning" -v c="$seuil_critical" -v W="$seuil_warning_haut" -v C="$seuil_critical_haut" 'BEGIN {
    if ((c != "" && r <= c + 0) || (C != "" && r >= C + 0)) print 2
    else if ((w != "" && r <= w + 0) || (W != "" && r >= W + 0)) print 1
    else print 0 }')
case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
echo "${l} - Niveau de nappe ${classe} pour la saison à ${nom} : -${profondeur} m sous le sol le $(date -d "${date_mesure%Z}Z" +%d/%m) (${record})${evolution} | 'profondeur'=-${profondeur}m;;;;0 'rang_saison'=${rang}%;${seuil_warning};${seuil_critical};0;100"
exit "$etat"
