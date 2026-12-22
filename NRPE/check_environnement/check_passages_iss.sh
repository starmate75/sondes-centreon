#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_passages_iss.sh
# Description : Passages visibles à l'œil nu de la Station spatiale
#               internationale au-dessus d'un lieu dans les -H heures : ISS
#               éclairée par le soleil, ciel du lieu à la nuit (soleil à plus
#               de 6° sous l'horizon), ISS à plus de -e degrés au-dessus de
#               l'horizon. Chaque passage donne ses heures locales, sa
#               hauteur maximale, sa direction d'apparition et de
#               disparition, et la couverture nuageuse prévue (Open-Meteo).
#               WARNING si un passage dégagé (nuages ≤ -n %) culmine à -w
#               degrés ou plus, CRITICAL à -c degrés ou plus (facultatif).
#               -p limite les passages retenus à une plage horaire locale
#               (ex. 12-01 : rien le matin, quand on dort).
#               Sans passage visible dans les -H heures, la sortie donne le
#               prochain dans les 15 jours.
#               Orbite : éléments moyens publiés par CelesTrak (sans clé,
#               cache de 6 h), propagés localement (Kepler + aplatissement
#               terrestre J2) : quelques secondes d'écart avec SGP4 sur 48 h.
# Date        : 2026-12-22
# Version     : 1.4
# Usage       : ./check_passages_iss.sh -l <lat,lon> [-H <heures>] [-e <°>] [-w <°>] [-c <°>] [-n <%>] [-p <HH-HH>] [-a] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Quimperlé, prochaines 24 h :
#   ./check_passages_iss.sh -l 47.8725,-3.5547
#
#   Seulement l'après-midi et le soir (de 12h00 à 00h59) :
#   ./check_passages_iss.sh -l 47.8725,-3.5547 -p 12-01
#
#   Tous les passages, même de jour (contrôle du calcul) :
#   ./check_passages_iss.sh -l 47.8725,-3.5547 -H 48 -a
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_passages_iss.sh -l "$_HOSTPOSITION$" -H "$_SERVICEHORIZON$" -e "$_SERVICEHAUTEURMIN$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$" -n "$_SERVICENUAGES$" -p "$_SERVICEPLAGE$"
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
readonly ORBITE="https://celestrak.org/NORAD/elements/gp.php?CATNR=25544&FORMAT=json"
readonly METEO="https://api.open-meteo.com/v1/forecast"
readonly CACHE="/var/tmp/centreon_iss_orbite.json"
export LC_ALL=C

afficher_aide() {
    echo "Usage : $(basename "$0") -l <lat,lon> [-H <heures>] [-e <°>] [-w <°>] [-c <°>] [-n <%>] [-p <HH-HH>] [-a] [-t <timeout>]"
    echo ""
    echo "  -l  Position, latitude,longitude (obligatoire)"
    echo "  -H  Horizon en heures (défaut: 24)"
    echo "  -e  Hauteur minimale au-dessus de l'horizon pour compter, en degrés (défaut: 10)"
    echo "  -w  Hauteur maximale d'un passage WARNING, en degrés (défaut: 40)"
    echo "  -c  Hauteur maximale d'un passage CRITICAL, en degrés (défaut: aucun)"
    echo "  -n  Couverture nuageuse maximale d'un passage dégagé, en % (défaut: 75)"
    echo "  -p  Plage horaire locale des passages retenus, HH-HH, fin exclue, passage minuit possible (défaut: toute la journée)"
    echo "  -a  Lister tous les passages, même de jour ou dans l'ombre (pas d'alerte)"
    echo "  -t  Timeout des appels HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Direction en degrés depuis le nord → point cardinal
direction() {
    local points=(N NE E SE S SO O NO)
    echo "${points[$(( ( ($1 + 22) % 360 ) / 45 ))]}"
}

position=""
horizon=24
hauteur_min=10
seuil_warning=40
seuil_critical=""
nuages_max=75
plage=""
tous=0
timeout=20

while getopts "l:H:e:w:c:n:p:at:h" opt; do
    case $opt in
        l) position="$OPTARG" ;;
        H) horizon="${OPTARG:-$horizon}" ;;
        e) hauteur_min="${OPTARG:-$hauteur_min}" ;;
        w) seuil_warning="${OPTARG:-$seuil_warning}" ;;
        c) seuil_critical="$OPTARG" ;;
        n) nuages_max="${OPTARG:-$nuages_max}" ;;
        p) plage="$OPTARG" ;;
        a) tous=1 ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$position" =~ ^(-?[0-9.]+),(-?[0-9.]+)$ ]] || { echo "UNKNOWN - Position manquante ou invalide (-l latitude,longitude)"; exit $UNKNOWN; }
latitude=${BASH_REMATCH[1]}
longitude=${BASH_REMATCH[2]}
if [[ -n "$plage" ]]; then
    [[ "$plage" =~ ^([0-9]{1,2})-([0-9]{1,2})$ ]] && (( 10#${BASH_REMATCH[1]} < 24 && 10#${BASH_REMATCH[2]} <= 24 )) \
        || { echo "UNKNOWN - Plage horaire invalide (-p HH-HH)"; exit $UNKNOWN; }
    plage_debut=$(( 10#${BASH_REMATCH[1]} ))
    plage_fin=$(( 10#${BASH_REMATCH[2]} % 24 ))
fi
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

# CelesTrak demande de ne pas réinterroger un même objet plus d'une fois
# toutes les 2 h ; l'orbite publiée change 2 à 3 fois par jour
if [[ ! -s "$CACHE" || $(( $(date +%s) - $(stat -c %Y "$CACHE") )) -gt 21600 ]]; then
    tmp=$(mktemp "${CACHE}.XXXXXX") || { echo "UNKNOWN - Impossible d'écrire dans $(dirname "$CACHE")"; exit $UNKNOWN; }
    trap 'rm -f "$tmp"' EXIT
    if curl -s --max-time "$timeout" -o "$tmp" "$ORBITE" 2>/dev/null && jq -e '.[0].MEAN_MOTION' "$tmp" &>/dev/null; then
        mv -f "$tmp" "$CACHE"
    else
        rm -f "$tmp"
        [[ -s "$CACHE" ]] && touch -d '-4 hours' "$CACHE"
    fi
fi
[[ -s "$CACHE" ]] || { echo "UNKNOWN - Orbite de l'ISS indisponible (CelesTrak injoignable)"; exit $UNKNOWN; }

IFS=$'\x1f' read -r epoque n0 ndot ecc incl raan argp m0 <<< "$(jq -r '.[0] | [.EPOCH, .MEAN_MOTION, .MEAN_MOTION_DOT, .ECCENTRICITY, .INCLINATION, .RA_OF_ASC_NODE, .ARG_OF_PERICENTER, .MEAN_ANOMALY] | map(tostring) | join("\u001f")' "$CACHE")"
t_epoque=$(TZ=UTC date -d "${epoque}" +%s.%N 2>/dev/null) || { echo "UNKNOWN - Époque de l'orbite illisible (${epoque})"; exit $UNKNOWN; }
maintenant=$(date +%s)
age_orbite=$(awk -v a="$maintenant" -v b="$t_epoque" 'BEGIN { printf "%d", (a - b) / 86400 }')
(( age_orbite > 5 )) && { echo "UNKNOWN - Orbite de l'ISS vieille de ${age_orbite} jours, calcul trop imprécis"; exit $UNKNOWN; }

# Passages au-dessus de -e degrés, pas de 10 s, affinés à la seconde près sur
# les bords : début<US>fin<US>culmination<US>hauteur_max<US>azimut_début<US>
# azimut_fin<US>visible (1 = éclairée et nuit au sol, sur au moins une minute)<US>
# début_visible<US>fin_visible<US>hauteur_max_visible<US>azimut_début_visible<US>
# azimut_fin_visible
# Recherche sur 15 jours au moins, pour annoncer le prochain passage visible
recherche=$(( horizon > 360 ? horizon : 360 ))
passages=$(awk -v t0="$maintenant" -v duree="$(( recherche * 3600 ))" -v te="$t_epoque" \
    -v n0="$n0" -v ndot="$ndot" -v ecc="$ecc" -v incl="$incl" -v raan0="$raan" -v argp0="$argp" -v m0="$m0" \
    -v lat="$latitude" -v lon="$longitude" -v emin="$hauteur_min" '
    function atan2d(y, x) { return atan2(y, x) * DEG }
    function asind(x) { return atan2(x, sqrt(1 - x * x)) * DEG }
    # Position de l ISS (repère inertiel du jour, km) à l instant t
    function iss(t,    dt, n, m, w, om, e, ea, i, nu, r, u, cu, su, co, so, ci, si) {
        dt = (t - te) / 86400
        n = n0 + 2 * ndot * dt
        m = (m0 + 360 * (n0 * dt + ndot * dt * dt) + DM * dt) % 360
        w = (argp0 + DW * dt) * RAD; om = (raan0 + DOM * dt) * RAD
        m *= RAD; ea = m
        for (i = 0; i < 8; i++) ea -= (ea - ecc * sin(ea) - m) / (1 - ecc * cos(ea))
        nu = atan2(sqrt(1 - ecc * ecc) * sin(ea), cos(ea) - ecc)
        r = A * (1 - ecc * cos(ea))
        u = w + nu; cu = cos(u); su = sin(u); co = cos(om); so = sin(om); ci = cos(INC); si = sin(INC)
        X = r * (co * cu - so * su * ci); Y = r * (so * cu + co * su * ci); Z = r * su * si
    }
    # Direction du soleil (repère inertiel du jour, vecteur unitaire)
    function soleil(t,    d, l, g, lam, eps) {
        d = t / 86400 + 2440587.5 - 2451545
        l = (280.460 + 0.9856474 * d) * RAD; g = (357.528 + 0.9856003 * d) * RAD
        lam = l + (1.915 * sin(g) + 0.020 * sin(2 * g)) * RAD; eps = (23.439 - 0.0000004 * d) * RAD
        SX = cos(lam); SY = cos(eps) * sin(lam); SZ = sin(eps) * sin(lam)
    }
    # Hauteur (EL) et azimut (AZ) de l ISS vus du lieu, hauteur du soleil
    # (ELS) et éclairement de l ISS (ECL) à l instant t
    function vue(t,    th, ct, st, ox, oy, oz, rx, ry, rz, s, e, z, d, sz, p, px, py, pz) {
        iss(t); soleil(t)
        th = ((280.46061837 + 360.98564736629 * (t / 86400 + 2440587.5 - 2451545)) % 360 + lon) * RAD
        ct = cos(th); st = sin(th)
        ox = OR * ct; oy = OR * st; oz = OZ
        rx = X - ox; ry = Y - oy; rz = Z - oz
        s = SF * ct * rx + SF * st * ry - CF * rz
        e = -st * rx + ct * ry
        z = CF * ct * rx + CF * st * ry + SF * rz
        d = sqrt(rx * rx + ry * ry + rz * rz)
        EL = asind(z / d); AZ = (atan2d(e, -s) + 360) % 360
        ELS = asind(CF * ct * SX + CF * st * SY + SF * SZ)
        # Ombre de la Terre : cylindre de rayon terrestre derrière elle
        p = X * SX + Y * SY + Z * SZ
        px = X - p * SX; py = Y - p * SY; pz = Z - p * SZ
        ECL = (p > 0 || sqrt(px * px + py * py + pz * pz) > 6378.137) ? 1 : 0
    }
    function visible() { return (EL >= emin && ELS < -6 && ECL) }
    # Instant (à la seconde) où la condition « au-dessus de emin » bascule entre a et b
    function bord(a, b, haut,    m) {
        while (b - a > 1) { m = int((a + b) / 2); vue(m); if ((EL >= emin) == haut) b = m; else a = m }
        return b
    }
    function clore() {
        if (!dans) return
        printf "%d\037%d\037%d\037%.0f\037%.0f\037%.0f\037%d\037%d\037%d\037%.0f\037%.0f\037%.0f\n", deb, fin, tmax, hmax, azd, azf, (nvis >= 6), vdeb, vfin, vmax, vazd, vazf
        dans = 0
    }
    BEGIN {
        PI = atan2(0, -1); RAD = PI / 180; DEG = 180 / PI
        MU = 398600.4418; RE = 6378.137; J2 = 0.00108263
        INC = incl * RAD
        A = (MU / (n0 * 2 * PI / 86400) ^ 2) ^ (1 / 3)
        P = A * (1 - ecc * ecc); NR = n0 * 360
        K = 1.5 * J2 * (RE / P) ^ 2 * NR
        DOM = -K * cos(INC)
        DW = K * (2 - 2.5 * sin(INC) ^ 2)
        DM = 0
        f = 1 / 298.257223563; e2 = f * (2 - f)
        SF = sin(lat * RAD); CF = cos(lat * RAD)
        N = RE / sqrt(1 - e2 * SF * SF)
        OR = N * CF; OZ = N * (1 - e2) * SF
        pas = 10; dans = 0
        vue(t0 - pas); prec_haut = (EL >= emin)
        for (t = t0; t <= t0 + duree; t += pas) {
            vue(t); haut = (EL >= emin)
            if (haut && !prec_haut) {
                deb = (t == t0) ? t : bord(t - pas, t, 1); vue(deb)
                azd = AZ; hmax = EL; tmax = deb; nvis = 0; vdeb = 0; vfin = 0; vmax = 0; dans = 1
                vue(t)
            }
            if (haut && dans) {
                if (EL > hmax) { hmax = EL; tmax = t }
                if (visible()) { nvis++; if (!vdeb) { vdeb = t; vazd = AZ }; vfin = t; vazf = AZ; if (EL > vmax) vmax = EL }
                fin = t; azf = AZ
            }
            if (!haut && prec_haut && dans) { fin = bord(t - pas, t, 0) - 1; vue(fin); azf = AZ; clore() }
            prec_haut = haut
        }
        clore()
    }')

meteo=$(curl -s --max-time "$timeout" "${METEO}?latitude=${latitude}&longitude=${longitude}&hourly=cloud_cover&timeformat=unixtime&forecast_days=4" 2>/dev/null)
# Couverture nuageuse prévue à l'heure qui contient l'instant donné
nuages_a() { jq -r --argjson t "$1" '[.hourly as $h | range(0; $h.time | length) | select($h.time[.] <= $t and $h.time[.] + 3600 > $t) | $h.cloud_cover[.]] | first // empty' <<< "$meteo" 2>/dev/null; }

# Vrai si l'instant donné tombe dans la plage horaire -p (toujours vrai sans -p)
dans_plage() {
    [[ -z "$plage" ]] && return 0
    local h=$(( 10#$(date -d "@$1" +%H) ))
    if (( plage_debut < plage_fin )); then
        (( h >= plage_debut && h < plage_fin ))
    else
        (( h >= plage_debut || h < plage_fin ))
    fi
}

jours=("" lun. mar. mer. jeu. ven. sam. dim.)
quand() {
    local j=""
    [[ "$(date -d "@$1" +%F)" != "$(date +%F)" ]] && j="${jours[$(date -d "@$1" +%u)]} $(date -d "@$1" +%d/%m) "
    echo "${j}$(date -d "@$1" +%Hh%M)"
}

details=()
etat=0
hauteur_alerte=0
nb=0
prochain=""
limite=$(( maintenant + horizon * 3600 ))
suivant=""
while IFS=$'\x1f' read -r deb fin tmax hmax azd azf vis vdeb vfin vmax vazd vazf; do
    [[ -z "$deb" ]] && continue
    if (( deb > limite )); then
        (( vis )) && [[ -z "$suivant" ]] && dans_plage "$vdeb" && suivant="$(quand "$vdeb"), culmine à ${vmax}°, $(direction "$vazd") → $(direction "$vazf")"
        continue
    fi
    if (( tous )); then
        details+=("$(quand "$deb")-$(date -d "@$fin" +%Hh%M) culmine à ${hmax}° vers $(date -d "@$tmax" +%Hh%M), $(direction "$azd") → $(direction "$azf")$( (( vis )) && echo ", VISIBLE $(date -d "@$vdeb" +%Hh%M)-$(date -d "@$vfin" +%Hh%M)")")
        continue
    fi
    (( vis )) || continue
    dans_plage "$vdeb" || continue
    nb=$(( nb + 1 ))
    n=$(nuages_a "$vdeb")
    ciel=""
    degage=1
    if [[ -n "$n" ]]; then
        ciel=", nuages ${n} %"
        (( n > nuages_max )) && { degage=0; ciel=", ciel couvert (${n} %)"; }
    fi
    if (( degage )); then
        [[ -n "$seuil_critical" ]] && (( vmax >= seuil_critical )) && etat=2
        (( etat < 2 && vmax >= seuil_warning )) && etat=1
        (( vmax > hauteur_alerte )) && hauteur_alerte=$vmax
    fi
    details+=("$(quand "$vdeb") à $(date -d "@$vfin" +%Hh%M), culmine à ${vmax}°, $(direction "$vazd") → $(direction "$vazf")${ciel}")
done <<< "$passages"

if (( tous )); then
    liste=$(printf '%s / ' "${details[@]}")
    echo "OK - $(grep -c . <<< "$passages") passages au-dessus de ${hauteur_min}° dans les ${horizon} h (orbite du $(date -d "@${t_epoque%.*}" '+%d/%m %Hh%M')) : ${liste% / }"
    exit $OK
fi

case $etat in
    2) l="CRITICAL"; titre="PASSAGE DE L'ISS TRÈS HAUT DANS LE CIEL" ;;
    1) l="WARNING"; titre="Passage de l'ISS bien visible" ;;
    *) l="OK"; titre="" ;;
esac
texte_plage=""
[[ -n "$plage" ]] && texte_plage=" entre $(printf "%02dh" "$plage_debut") et $(printf "%02dh" "$plage_fin")"
if (( nb == 0 )); then
    if [[ -n "$suivant" ]]; then
        message="Aucun passage visible de l'ISS${texte_plage} dans les ${horizon} h — prochain : ${suivant}"
    else
        message="Aucun passage visible de l'ISS${texte_plage} dans les ${recherche} h"
    fi
else
    liste=$(printf '%s / ' "${details[@]}")
    [[ -z "$titre" ]] && titre="${nb} passage(s) visible(s) de l'ISS dans les ${horizon} h"
    message="${titre} — ${liste% / }"
fi
echo "${l} - ${message} | 'passages_visibles'=${nb};;;0 'hauteur_max'=${hauteur_alerte};${seuil_warning};${seuil_critical};0;90"
exit "$etat"
