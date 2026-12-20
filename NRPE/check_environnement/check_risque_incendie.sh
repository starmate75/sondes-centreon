#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_risque_incendie.sh
# Description : Risque météorologique de feu de forêt : Indice Forêt Météo
#               (IFM, le FWI canadien de Van Wagner, 1987), celui de la
#               « météo des forêts » de Météo-France et d'EFFIS. Ni l'un ni
#               l'autre ne publie de valeur interrogeable sans compte : la
#               sonde calcule l'indice elle-même, jour par jour depuis le
#               1er mars (démarrage standard des codes d'humidité), à partir
#               de la météo horaire d'Open-Meteo (historique des prévisions,
#               sans clé) : température, humidité et vent à midi solaire
#               (12h UTC), pluie des 24 h précédentes.
#               Classes EFFIS : < 5.2 très faible, 5.2 faible, 11.2 modéré,
#               21.3 élevé, 38 très élevé, 50 extrême. L'état porte sur le
#               pire indice entre aujourd'hui et après-demain.
#               Cache : /var/tmp/centreon_incendie_<lat>_<lon>.json (3 h).
# Date        : 2026-10-09
# Version     : 1.1
# Usage       : ./check_risque_incendie.sh -l <lat,lon> [-w <IFM>] [-c <IFM>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Domicile :
#   ./check_risque_incendie.sh -l 47.8725,-3.5547
#
#   Alerte dès un risque modéré :
#   ./check_risque_incendie.sh -l 47.8725,-3.5547 -w 11.2 -c 21.3
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_risque_incendie.sh -l "$_HOSTPOSITION$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly API="https://historical-forecast-api.open-meteo.com/v1/forecast"
readonly DUREE_CACHE=10800
export LC_ALL=C

afficher_aide() {
    echo "Usage : $(basename "$0") -l <lat,lon> [-w <IFM>] [-c <IFM>] [-t <timeout>]"
    echo ""
    echo "  -l  Position, latitude,longitude (obligatoire)"
    echo "  -w  Indice WARNING (défaut: 21.3, risque élevé)"
    echo "  -c  Indice CRITICAL (défaut: 38, risque très élevé)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 30)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

position=""
seuil_warning=21.3
seuil_critical=38
timeout=30

while getopts "l:w:c:t:h" opt; do
    case $opt in
        l) position="$OPTARG" ;;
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

# Saison de calcul : depuis le 1er mars, de l'année précédente avant mars
annee=$(date -u +%Y)
(( 10#$(date -u +%m) < 3 )) && annee=$(( annee - 1 ))
debut="${annee}-03-01"
fin=$(date -u -d '+2 days' +%F)

cache="/var/tmp/centreon_incendie_${latitude}_${longitude}.json"
if [[ ! -s "$cache" || $(( $(date +%s) - $(stat -c %Y "$cache") )) -gt $DUREE_CACHE ]]; then
    json=$(curl -s --max-time "$timeout" "${API}?latitude=${latitude}&longitude=${longitude}&hourly=temperature_2m,relative_humidity_2m,wind_speed_10m,precipitation&start_date=${debut}&end_date=${fin}&timeformat=unixtime" 2>/dev/null)
    if jq -e '.hourly.time | length > 0' <<< "$json" &>/dev/null; then
        printf '%s' "$json" > "${cache}.$$" && mv -f "${cache}.$$" "$cache"
    elif [[ ! -s "$cache" ]]; then
        echo "UNKNOWN - API Open-Meteo injoignable ou réponse vide : $(jq -r '.reason // "pas de JSON"' <<< "$json" 2>/dev/null)"
        exit $UNKNOWN
    fi
fi

aujourdhui=$(date -u +%F)
# Une ligne par jour : date<US>IFM<US>FFMC<US>DMC<US>DC<US>ISI<US>BUI<US>T<US>HR<US>vent<US>pluie
calcul=$(jq -r '.hourly as $h | range(0; $h.time | length) | [$h.time[.], $h.temperature_2m[.], $h.relative_humidity_2m[.], $h.wind_speed_10m[.], ($h.precipitation[.] // 0)] | map(tostring) | join(" ")' "$cache" | awk '
    BEGIN {
        split("6.5 7.5 9.0 12.8 13.9 13.9 12.4 10.9 9.4 8.0 7.0 6.0", LE, " ")
        split("-1.6 -1.6 -1.6 0.9 3.8 5.8 6.4 5.0 2.4 0.4 -1.6 -1.6", LF, " ")
        ffmc = 85; dmc = 6; dc = 15; pluie = 0
    }
    $2 == "null" || $3 == "null" || $4 == "null" { pluie += ($5 == "null") ? 0 : $5; next }
    {
        pluie += $5
        if (strftime("%H", $1, 1) != "12") next
        t = $2; h = ($3 > 100) ? 100 : $3; v = $4; r = pluie; pluie = 0
        mois = strftime("%m", $1, 1) + 0

        # FFMC : humidité des combustibles fins
        mo = 147.2 * (101 - ffmc) / (59.5 + ffmc)
        if (r > 0.5) {
            rf = r - 0.5
            mo2 = mo + 42.5 * rf * exp(-100 / (251 - mo)) * (1 - exp(-6.93 / rf))
            if (mo > 150) mo2 += 0.0015 * (mo - 150) ^ 2 * sqrt(rf)
            mo = (mo2 > 250) ? 250 : mo2
        }
        ed = 0.942 * h ^ 0.679 + 11 * exp((h - 100) / 10) + 0.18 * (21.1 - t) * (1 - exp(-0.115 * h))
        ew = 0.618 * h ^ 0.753 + 10 * exp((h - 100) / 10) + 0.18 * (21.1 - t) * (1 - exp(-0.115 * h))
        if (mo > ed) {
            k = (0.424 * (1 - (h / 100) ^ 1.7) + 0.0694 * sqrt(v) * (1 - (h / 100) ^ 8)) * 0.581 * exp(0.0365 * t)
            m = ed + (mo - ed) * 10 ^ (-k)
        } else if (mo < ew) {
            k = (0.424 * (1 - ((100 - h) / 100) ^ 1.7) + 0.0694 * sqrt(v) * (1 - ((100 - h) / 100) ^ 8)) * 0.581 * exp(0.0365 * t)
            m = ew - (ew - mo) * 10 ^ (-k)
        } else m = mo
        ffmc = 59.5 * (250 - m) / (147.2 + m)
        if (ffmc > 101) ffmc = 101; if (ffmc < 0) ffmc = 0

        # DMC : humus peu profond
        tt = (t < -1.1) ? -1.1 : t
        rk = 1.894 * (tt + 1.1) * (100 - h) * LE[mois] * 1e-4
        if (r > 1.5) {
            re = 0.92 * r - 1.27
            mo = 20 + exp(5.6348 - dmc / 43.43)
            b = (dmc <= 33) ? 100 / (0.5 + 0.3 * dmc) : (dmc <= 65) ? 14 - 1.3 * log(dmc) : 6.2 * log(dmc) - 17.2
            mr = mo + 1000 * re / (48.77 + b * re)
            pr = 244.72 - 43.43 * log(mr - 20)
            if (pr < 0) pr = 0
        } else pr = dmc
        dmc = pr + rk; if (dmc < 0) dmc = 0

        # DC : sécheresse profonde
        tt = (t < -2.8) ? -2.8 : t
        pe = (0.36 * (tt + 2.8) + LF[mois]) / 2; if (pe < 0) pe = 0
        if (r > 2.8) {
            rd = 0.83 * r - 1.27
            qo = 800 * exp(-dc / 400)
            dr = dc - 400 * log(1 + 3.937 * rd / qo)
            if (dr < 0) dr = 0
        } else dr = dc
        dc = dr + pe

        # ISI, BUI, FWI
        fm = 147.2 * (101 - ffmc) / (59.5 + ffmc)
        isi = 0.208 * exp(0.05039 * v) * 91.9 * exp(-0.1386 * fm) * (1 + fm ^ 5.31 / 4.93e7)
        if (dmc == 0 && dc == 0) bui = 0
        else if (dmc <= 0.4 * dc) bui = 0.8 * dc * dmc / (dmc + 0.4 * dc)
        else bui = dmc - (1 - 0.8 * dc / (dmc + 0.4 * dc)) * (0.92 + (0.0114 * dmc) ^ 1.7)
        if (bui < 0) bui = 0
        bb = (bui <= 80) ? 0.1 * isi * (0.626 * bui ^ 0.809 + 2) : 0.1 * isi * (1000 / (25 + 108.64 * exp(-0.023 * bui)))
        fwi = (bb <= 1) ? bb : exp(2.72 * (0.434 * log(bb)) ^ 0.647)
        printf "%s\037%.1f\037%.1f\037%.1f\037%.0f\037%.1f\037%.1f\037%.1f\037%.0f\037%.0f\037%.1f\n", strftime("%F", $1, 1), fwi, ffmc, dmc, dc, isi, bui, t, h, v, r
    }')

[[ -z "$calcul" ]] && { echo "UNKNOWN - Aucune donnée météo exploitable depuis le ${debut}"; exit $UNKNOWN; }
jour_actuel=$(/usr/bin/grep "^${aujourdhui}"$'\x1f' <<< "$calcul")
[[ -z "$jour_actuel" ]] && { echo "UNKNOWN - Pas de calcul pour aujourd'hui (${aujourdhui}) : données incomplètes"; exit $UNKNOWN; }
IFS=$'\x1f' read -r _ ifm ffmc dmc dc isi bui temp hr vent pluie <<< "$jour_actuel"
# Pire jour entre aujourd'hui et après-demain
IFS=$'\x1f' read -r jour_pire ifm_pire <<< "$(awk -F'\037' -v d="$aujourdhui" '$1 >= d && ($2 > m || n == 0) { m = $2; j = $1; n = 1 } END { printf "%s\037%s", j, m }' <<< "$calcul")"

classe() {
    awk -v i="$1" 'BEGIN { print (i < 5.2) ? "très faible" : (i < 11.2) ? "faible" : (i < 21.3) ? "modéré" : (i < 38) ? "élevé" : (i < 50) ? "très élevé" : "extrême" }'
}

etat=$(awk -v i="$ifm_pire" -v w="$seuil_warning" -v c="$seuil_critical" 'BEGIN { print (i >= c) ? 2 : (i >= w) ? 1 : 0 }')
case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac

texte="Risque incendie $(classe "$ifm") aujourd'hui (IFM ${ifm}"
texte+=", à midi ${temp} °C, ${hr} % d'humidité, vent ${vent} km/h)"
if [[ "$jour_pire" != "$aujourdhui" ]] && awk -v a="$ifm" -v b="$ifm_pire" 'BEGIN { exit !(b > a) }'; then
    jours_fr=("" lun. mar. mer. jeu. ven. sam. dim.)
    texte+=" — $(classe "$ifm_pire") prévu ${jours_fr[$(date -d "$jour_pire" +%u)]} $(date -d "$jour_pire" +%d/%m) (IFM ${ifm_pire})"
fi
texte+=" / sécheresse profonde DC ${dc}"
echo "${l} - ${texte} | 'ifm'=${ifm};${seuil_warning};${seuil_critical};0; 'ifm_max_prevu'=${ifm_pire};${seuil_warning};${seuil_critical};0; 'ffmc'=${ffmc};;;0;101 'dmc'=${dmc};;;0; 'dc'=${dc};;;0; 'isi'=${isi};;;0; 'bui'=${bui};;;0;"
exit "$etat"
