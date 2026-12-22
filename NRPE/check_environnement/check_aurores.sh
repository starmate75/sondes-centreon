#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_aurores.sh
# Description : Créneaux horaires où une aurore boréale serait visible depuis
#               un lieu : indice Kp prévu par le Space Weather Prediction
#               Center de la NOAA (sans clé) au-dessus du seuil, pendant la
#               nuit noire (du coucher du soleil + 1 h au lever - 1 h, d'après
#               Open-Meteo), dans les -H heures. Chaque créneau donne ses
#               heures locales, le Kp maximal et la couverture nuageuse
#               moyenne prévue. Une heure couverte à plus de -n % de nuages
#               ne compte pas : un Kp fort sous un ciel bouché est signalé
#               mais ne déclenche pas d'alerte. Depuis la Bretagne (~48° N), une aurore
#               devient visible à l'œil nu vers Kp 7 et photographiable vers
#               Kp 6 : défauts -w 6 et -c 7. Sans créneau, le message donne
#               la meilleure heure de nuit et son Kp.
# Date        : 2026-12-22
# Version     : 1.6
# Usage       : ./check_aurores.sh -l <lat,lon> [-H <heures>] [-w <kp>] [-c <kp>] [-n <%>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Quimperlé, prochaines 48 h :
#   ./check_aurores.sh -l 47.8725,-3.5547 -H 48
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_aurores.sh -l "$_HOSTPOSITION$" -H "$_SERVICEHORIZON$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$" -n "$_SERVICENUAGES$"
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
readonly PREVISION="https://services.swpc.noaa.gov/products/noaa-planetary-k-index-forecast.json"
readonly ACTUEL="https://services.swpc.noaa.gov/json/planetary_k_index_1m.json"
readonly ALERTES="https://services.swpc.noaa.gov/products/alerts.json"
readonly METEO="https://api.open-meteo.com/v1/forecast"
export LC_ALL=C

# Temps accordé au prochain appel : -t au plus, 50 s pour l'ensemble (Centreon coupe à 60 s)
reste() {
    local r=$(( 50 - SECONDS ))
    (( r > timeout )) && r=$timeout
    (( r < 1 )) && r=1
    echo "$r"
}

afficher_aide() {
    echo "Usage : $(basename "$0") -l <lat,lon> [-H <heures>] [-w <kp>] [-c <kp>] [-n <%>] [-t <timeout>]"
    echo ""
    echo "  -l  Position, latitude,longitude (obligatoire, pour les nuages)"
    echo "  -H  Horizon de prévision en heures (défaut: 48)"
    echo "  -w  Kp WARNING, aurore photographiable (défaut: 6)"
    echo "  -c  Kp CRITICAL, aurore visible à l'œil nu (défaut: 7)"
    echo "  -n  Couverture nuageuse maximale d'une heure visible, en % (défaut: 75)"
    echo "  -t  Timeout des appels HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

position=""
horizon=48
seuil_warning=6
seuil_critical=7
nuages_max=75
timeout=20

while getopts "l:H:w:c:n:t:h" opt; do
    case $opt in
        l) position="$OPTARG" ;;
        H) horizon="${OPTARG:-$horizon}" ;;
        w) seuil_warning="${OPTARG:-$seuil_warning}" ;;
        c) seuil_critical="${OPTARG:-$seuil_critical}" ;;
        n) nuages_max="${OPTARG:-$nuages_max}" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$position" =~ ^(-?[0-9.]+),(-?[0-9.]+)$ ]] || { echo "UNKNOWN - Position manquante ou invalide (-l latitude,longitude)"; exit $UNKNOWN; }
latitude=${BASH_REMATCH[1]}
longitude=${BASH_REMATCH[2]}
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

prevision=$(curl -s --max-time "$(reste)" "$PREVISION" 2>/dev/null)
jq -e 'type == "array" and length > 0' <<< "$prevision" &>/dev/null || { echo "UNKNOWN - Prévision Kp de la NOAA injoignable ou illisible"; exit $UNKNOWN; }

maintenant=$(date +%s)
fin=$(( maintenant + horizon * 3600 ))

meteo=$(curl -s --max-time "$(reste)" "${METEO}?latitude=${latitude}&longitude=${longitude}&hourly=cloud_cover&daily=sunrise,sunset&timeformat=unixtime&forecast_days=5&past_days=1" 2>/dev/null)
jq -e '.daily.sunset' <<< "$meteo" &>/dev/null || { echo "UNKNOWN - Heures de lever/coucher du soleil indisponibles (Open-Meteo)"; exit $UNKNOWN; }

# Tranches horaires de nuit noire dans l'horizon, coupées aux bornes de la
# nuit : début<US>fin<US>kp<US>nuages (Kp du créneau NOAA de 3 h, heure UTC,
# qui contient l'heure)
# TZ=UTC : jq 1.6 (Debian 12) décale fromdateiso8601 d'une heure en heure d'été
heures=$(TZ=UTC jq -r --argjson debut "$(( maintenant - maintenant % 3600 ))" --argjson fin "$fin" --slurpfile kp <(echo "$prevision") '
    ($kp[0] | map(select(.observed != "observed") | {t: (.time_tag + "Z" | fromdateiso8601), k: (.kp | tonumber)})) as $k
    | .daily as $d | .hourly as $h
    | [range(0; $d.sunset | length - 1) | {debut: ($d.sunset[.] + 3600), fin: ($d.sunrise[. + 1] - 3600)}] as $nuits
    | range(0; $h.time | length) | $h.time[.] as $t | $h.cloud_cover[.] as $n
    | select($t >= $debut and $t <= $fin)
    | ([$nuits[] | select($t < .fin and $t + 3600 > .debut)] | first) as $nuit
    | select($nuit != null)
    | ([$k[] | select($t >= .t and $t < .t + 10800) | .k] | first) as $kv
    | select($kv != null)
    | "\([$t, $nuit.debut] | max)\u001f\([$t + 3600, $nuit.fin] | min)\u001f\($kv)\u001f\($n // "")"
' <<< "$meteo" 2>/dev/null)
[[ -z "$heures" ]] && { echo "UNKNOWN - Aucune heure de nuit couverte par la prévision Kp dans les ${horizon} h"; exit $UNKNOWN; }

kp_actuel=$(curl -s --max-time "$(reste)" "$ACTUEL" 2>/dev/null | jq -r '.[-1].estimated_kp // empty' 2>/dev/null)
veille=$(curl -s --max-time "$(reste)" "$ALERTES" 2>/dev/null | jq -r --arg depuis "$(date -u -d '-36 hours' '+%Y-%m-%d %H:%M')" '
    [.[] | select(.issue_datetime >= $depuis) | .message | split("\n")[] | select(test("^(WATCH|WARNING|ALERT): Geomagnetic")) | sub(" +$"; "")] | first // empty' 2>/dev/null)

# Heures où le ciel est assez dégagé pour voir quelque chose (nébulosité
# inconnue = dégagée, faute de mieux)
degagees=$(awk -F'\037' -v n="$nuages_max" '$4 == "" || $4 + 0 <= n + 0' <<< "$heures")

# Regroupement des heures dégagées consécutives au-dessus du seuil WARNING
# en créneaux : début<US>fin<US>kp_max<US>nuages_moyens
creneaux=$(awk -F'\037' -v w="$seuil_warning" '
    function clore() { if (n) printf "%d\037%d\037%s\037%d\n", deb, prec, kmax, (nb_n ? somme / nb_n : -1); n = 0 }
    $3 + 0 >= w + 0 {
        if (n && $1 != prec) clore()
        if (!n) { deb = $1; kmax = $3; somme = 0; nb_n = 0 }
        n++; prec = $2; if ($3 + 0 > kmax + 0) kmax = $3
        if ($4 != "") { somme += $4; nb_n++ }
        next }
    { clore() }
    END { clore() }' <<< "$degagees")

jours=("" lun. mar. mer. jeu. ven. sam. dim.)
# Nuit d'appartenance d'un instant : celle qui a commencé le soir précédent
nuit_de() { local e=$(( $1 - 43200 )); echo "nuit du ${jours[$(date -d "@${e}" +%u)]} $(date -d "@${e}" +%d/%m)"; }

kp_max=$(cut -d$'\x1f' -f3 <<< "$heures" | sort -g | tail -1)
kp_visible=$(cut -d$'\x1f' -f3 <<< "$degagees" | sort -g | tail -1)
etat=$(awk -v k="${kp_visible:-0}" -v w="$seuil_warning" -v c="$seuil_critical" 'BEGIN { print (k >= c) ? 2 : (k >= w) ? 1 : 0 }')

if [[ -n "$creneaux" ]]; then
    details=()
    while IFS=$'\x1f' read -r deb fin_c kmax nuages_moy; do
        [[ -z "$deb" ]] && continue
        nuages=""
        (( nuages_moy >= 0 )) && nuages=", nuages ${nuages_moy} %"
        oeil="photo"
        awk -v k="$kmax" -v c="$seuil_critical" 'BEGIN { exit !(k >= c) }' && oeil="ŒIL NU"
        details+=("$(nuit_de "$deb") de $(date -d "@${deb}" +%Hh%M) à $(date -d "@${fin_c}" +%Hh%M) (Kp ${kmax}, ${oeil}${nuages})")
    done <<< "$creneaux"
    liste=$(printf '%s / ' "${details[@]}")
    if (( etat == 2 )); then message="AURORE VISIBLE À L'ŒIL NU POSSIBLE — ${liste% / }"
    else message="Aurore photographiable possible (pose longue, horizon nord dégagé) — ${liste% / }"; fi
elif awk -v k="$kp_max" -v w="$seuil_warning" 'BEGIN { exit !(k >= w) }'; then
    # Kp suffisant, mais seulement sous les nuages
    IFS=$'\x1f' read -r t_best _ kp_best nuages_best <<< "$(sort -t$'\x1f' -k3,3gr -k1,1n <<< "$heures" | head -1)"
    message="Pas d'aurore visible attendue dans les ${horizon} h : Kp ${kp_best} prévu $(nuit_de "$t_best") à $(date -d "@${t_best}" +%Hh%M), mais ciel couvert (nuages ${nuages_best} %)"
else
    IFS=$'\x1f' read -r t_best _ kp_best nuages_best <<< "$(sort -t$'\x1f' -k3,3gr -k1,1n <<< "$heures" | head -1)"
    message="Pas d'aurore visible attendue dans les ${horizon} h — meilleure heure de nuit : $(nuit_de "$t_best") à $(date -d "@${t_best}" +%Hh%M), Kp ${kp_best} (seuil ${seuil_warning})"
fi
case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
actuel=""
[[ -n "$kp_actuel" ]] && actuel=" — Kp actuel ${kp_actuel}"
note_veille=""
[[ -n "$veille" ]] && note_veille=" — NOAA : ${veille}"
echo "${l} - ${message}${actuel}${note_veille} | 'kp_prevu'=${kp_max};${seuil_warning};${seuil_critical};0;9 'kp_actuel'=${kp_actuel:-0};;;0;9"
exit "$etat"
