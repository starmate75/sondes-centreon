#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_maree_sentiers.sh
# Description : Annonce les créneaux où une rivière soumise à la marée
#               dépassera une hauteur donnée (sentiers des berges
#               impraticables), à partir de la prévision horaire du niveau
#               de la mer à l'embouchure (API marine Open-Meteo, sans clé).
#               Hauteur prévue en amont = A + B × niveau de la mer, décalée
#               de -d minutes (temps de remontée de la marée). Valeurs par
#               défaut calées sur l'Ellé à Quimperlé (Vigicrues J490201002)
#               contre la mer au Pouldu, 54 pleines mers de septembre et
#               octobre 2026 : écart-type 7,6 cm. La marée seule ignore le
#               débit de la rivière : une station amont hors marée (-a,
#               défaut l'Ellé à Arzano) sert d'indicateur avancé. Au-dessus
#               de son niveau d'étiage (-n), la hauteur prévue est relevée de
#               K × (niveau amont - étiage) ; K (-K) vaut 1 par prudence,
#               faute de crue pour le caler (Arzano est resté entre 0,29 et
#               0,42 m de juillet à octobre 2026).
#               Deux seuils : -L (alerte, sentiers à la limite) et -C
#               (critique, impraticables ; 2,43 m mesurés le 09/10/2026 =
#               10 cm de trop). Mesure réelle (Vigicrues, -s) au-dessus de
#               -C → CRITICAL ; au-dessus de -L, ou marée prévue au-dessus
#               de -L dans les -H minutes → WARNING. Le début et la fin des
#               créneaux sont interpolés entre les points horaires.
# Date        : 2026-10-09
# Version     : 1.7
# Usage       : ./check_maree_sentiers.sh [-L <m>] [-C <m>] [-H <minutes>] [-s <station>] [-p <lat,lon>] [-A <m>] [-B <coef>] [-d <min>] [-a <station>] [-n <m>] [-K <coef>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Sentiers de la Laïta à Quimperlé, limite à 2,10 m, impraticables à 2,30 m :
#   ./check_maree_sentiers.sh
#
#   Prévenir 2 h à l'avance, seuils à 2,20 et 2,40 m :
#   ./check_maree_sentiers.sh -L 2.20 -C 2.40 -H 120
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_maree_sentiers.sh -L "$_SERVICESEUIL$" -C "$_SERVICESEUILCRITIQUE$" -H "$_SERVICEHORIZON$" -s "$_SERVICESTATION$" -p "$_SERVICEPOSITIONMER$" -A "$_SERVICECALAGEA$" -B "$_SERVICECALAGEB$" -d "$_SERVICEDECALAGE$" -a "$_SERVICESTATIONAMONT$" -n "$_SERVICEETIAGEAMONT$" -K "$_SERVICECOEFAMONT$"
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
readonly API="https://marine-api.open-meteo.com/v1/marine"
readonly VIGICRUES="https://www.vigicrues.gouv.fr/services/observations.json/index.php"
readonly AGE_MESURE_MAX=10800
export LC_ALL=C

afficher_aide() {
    echo "Usage : $(basename "$0") [-L <m>] [-C <m>] [-H <minutes>] [-s <station>] [-p <lat,lon>] [-A <m>] [-B <coef>] [-d <min>] [-a <station>] [-n <m>] [-K <coef>] [-t <timeout>]"
    echo ""
    echo "  -L  Hauteur d'alerte, sentiers à la limite, en m (défaut: 2.10)"
    echo "  -C  Hauteur critique, sentiers impraticables, en m (défaut: 2.30)"
    echo "  -H  Préavis : annonce les créneaux qui commencent dans les N minutes (défaut: 30)"
    echo "  -s  Station Vigicrues de la mesure réelle (défaut: J490201002, Ellé à Quimperlé ; vide = aucune)"
    echo "  -p  Position de l'embouchure, latitude,longitude (défaut: 47.77,-3.55, Le Pouldu)"
    echo "  -A  Constante de la loi hauteur = A + B × mer, en m (défaut: 0.941)"
    echo "  -B  Pente de cette loi (défaut: 0.927)"
    echo "  -d  Décalage de la pleine mer entre l'embouchure et la station, en minutes (défaut: 90)"
    echo "  -a  Station Vigicrues amont hors marée, indicateur de crue (défaut: J474201001, Ellé à Arzano ; vide = aucune)"
    echo "  -n  Niveau d'étiage de la station amont, en m (défaut: 0.45)"
    echo "  -K  Part de la hausse amont reportée sur la hauteur prévue (défaut: 1)"
    echo "  -t  Budget total des appels HTTP en secondes (défaut: 50 ; le moteur tue la sonde à 60)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

seuil="2.10"
seuil_critique="2.30"
horizon=30
station="J490201002"
position="47.77,-3.55"
constante="0.941"
pente="0.927"
decalage=90
amont="J474201001"
etiage="0.45"
coef_amont=1
timeout=50

while getopts "L:C:H:s:p:A:B:d:a:n:K:t:h" opt; do
    case $opt in
        L) seuil="${OPTARG:-$seuil}" ;;
        C) seuil_critique="${OPTARG:-$seuil_critique}" ;;
        H) horizon="${OPTARG:-$horizon}" ;;
        s) station="$OPTARG" ;;
        p) position="${OPTARG:-$position}" ;;
        A) constante="${OPTARG:-$constante}" ;;
        B) pente="${OPTARG:-$pente}" ;;
        d) decalage="${OPTARG:-$decalage}" ;;
        a) amont="$OPTARG" ;;
        n) etiage="${OPTARG:-$etiage}" ;;
        K) coef_amont="${OPTARG:-$coef_amont}" ;;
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

[[ "$horizon" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Préavis invalide (-H en minutes entières)"; exit $UNKNOWN; }
[[ "$position" =~ ^(-?[0-9.]+),(-?[0-9.]+)$ ]] || { echo "UNKNOWN - Position invalide (-p latitude,longitude)"; exit $UNKNOWN; }
latitude=${BASH_REMATCH[1]}
longitude=${BASH_REMATCH[2]}
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

json=$(curl -s --max-time "$(reste)" "${API}?latitude=${latitude}&longitude=${longitude}&hourly=sea_level_height_msl&timezone=UTC&timeformat=unixtime&past_days=1&forecast_days=3&cell_selection=sea" 2>/dev/null)
code=$?
[[ $code -ne 0 || -z "$json" ]] && { echo "UNKNOWN - API marine Open-Meteo injoignable (curl exit ${code})"; exit $UNKNOWN; }
jq -e '.hourly.sea_level_height_msl' <<< "$json" &>/dev/null || { echo "UNKNOWN - Prévision illisible : $(jq -r '.reason // "JSON invalide"' <<< "$json" 2>/dev/null)"; exit $UNKNOWN; }

# Dernière mesure Vigicrues d'une station et sa variation sur 6 h : hauteur<US>date<US>variation<US>commune
mesure_vigicrues() {
    curl -sL --max-time "$(reste)" "${VIGICRUES}?CdStationHydro=${1}&GrdSerie=H&FormatDate=iso" 2>/dev/null \
        | sed '/^<!--/d' | jq -r '.Serie.ObssHydro as $o | ($o[-1] // empty) as $d
            | ($d.DtObsHydro | sub("\\+00:00$"; "Z") | fromdateiso8601) as $t
            | ([$o[] | select((.DtObsHydro | sub("\\+00:00$"; "Z") | fromdateiso8601) <= $t - 21600)] | last.ResObsHydro) as $avant
            | "\($d.ResObsHydro)\u001f\($d.DtObsHydro)\u001f\(if $avant then ($d.ResObsHydro - $avant) * 100 | round / 100 else "" end)\u001f\(.Serie.LbStationHydro // "" | sub(" *\\[.*"; ""))"' 2>/dev/null
}

# ── Indicateur avancé : la rivière en amont, hors marée
maintenant=$(date +%s)
correction=0
amont_texte=""
hauteur_amont=""
if [[ -n "$amont" ]]; then
    IFS=$'\x1f' read -r hauteur_amont date_amont variation_amont nom_amont <<< "$(TZ=UTC mesure_vigicrues "$amont")"
    if [[ -n "$hauteur_amont" ]] && (( maintenant - $(date -d "$date_amont" +%s) <= AGE_MESURE_MAX )); then
        correction=$(awk -v h="$hauteur_amont" -v e="$etiage" -v k="$coef_amont" 'BEGIN { c = k * (h - e); printf "%.2f", (c > 0) ? c : 0 }')
        evol=""
        [[ -n "$variation_amont" ]] && evol=$(awk -v v="$variation_amont" 'BEGIN { if (v > -0.005 && v < 0.005) print ", stable"; else printf ", %+.2f m en 6 h", v }')
        if awk -v c="$correction" 'BEGIN { exit !(c > 0) }'; then
            amont_texte=" / CRUE en amont : ${nom_amont:-station amont} à ${hauteur_amont} m${evol}, hauteurs prévues relevées de ${correction} m"
        else
            amont_texte=" / ${nom_amont:-amont} ${hauteur_amont} m${evol}, pas de crue"
        fi
    else
        hauteur_amont=""
        amont_texte=" / station amont ${amont} : pas de mesure récente"
    fi
fi

# Série horaire convertie en hauteur à la station et décalée dans le temps,
# puis découpée en créneaux contigus au-dessus du seuil. Les passages du
# seuil sont interpolés entre deux points horaires : sans cela, le début
# annoncé peut avoir une demi-heure d'erreur, autant que le préavis.
# début<US>fin<US>hauteur_max<US>heure_du_max<US>dans_le_préavis (1/0)
creneaux=$(jq -r --argjson a "$constante" --argjson k "$correction" --argjson b "$pente" --argjson d "$(( decalage * 60 ))" \
    --argjson s "$seuil" --argjson now "$maintenant" --argjson fin "$(( maintenant + horizon * 60 ))" '
    def croise(p; q): (p.t + ($s - p.h) / (q.h - p.h) * (q.t - p.t)) | floor;
    [.hourly.time, .hourly.sea_level_height_msl] | transpose
    | map(select(.[1] != null) | {t: (.[0] + $d), h: ($a + $b * .[1] + $k)})
    | map(select(.t >= $now - 7200))
    | reduce .[] as $p ({liste: [], courant: null, prec: null};
        (if $p.h >= $s then
            if .courant == null then
                .courant = {debut: (if .prec != null then croise(.prec; $p) else $p.t end), fin: $p.t, max: $p.h, tmax: $p.t}
            else .courant.fin = $p.t | (if $p.h > .courant.max then .courant.max = $p.h | .courant.tmax = $p.t else . end) end
        else
            .prec as $q | (if .courant != null then .liste += [.courant | .fin = croise($q; $p)] else . end) | .courant = null
        end) | .prec = $p)
    | (.liste + (if .courant != null then [.courant] else [] end))
    | map(select(.fin >= $now))[]
    | "\(.debut)\u001f\(.fin)\u001f\(.max * 100 | round / 100)\u001f\(.tmax)\u001f\(if .debut <= $fin then 1 else 0 end)"
' <<< "$json" 2>/dev/null)

# ── Mesure réelle
mesure=""
etat=$OK
if [[ -n "$station" ]]; then
    obs=$(curl -sL --max-time "$(reste)" "${VIGICRUES}?CdStationHydro=${station}&GrdSerie=H&FormatDate=iso" 2>/dev/null \
        | sed '/^<!--/d' | jq -r '.Serie.ObssHydro[-1] // empty | "\(.ResObsHydro)\u001f\(.DtObsHydro)"' 2>/dev/null)
    if [[ -n "$obs" ]]; then
        IFS=$'\x1f' read -r hauteur date_obs <<< "$obs"
        age=$(( maintenant - $(date -d "$date_obs" +%s) ))
        if (( age <= AGE_MESURE_MAX )); then
            mesure=" — mesuré ${hauteur} m à $(date -d "$date_obs" +%Hh%M)"
            if awk -v h="$hauteur" -v s="$seuil_critique" 'BEGIN { exit !(h >= s) }'; then
                etat=$CRITICAL
            elif awk -v h="$hauteur" -v s="$seuil" 'BEGIN { exit !(h >= s) }'; then
                etat=$WARNING
            fi
        fi
    fi
fi

# Jour d'un horodatage relatif à aujourd'hui : "", "demain " ou "le JJ/MM "
jour_relatif() {
    local j
    j=$(date -d "@$1" +%F)
    if [[ "$j" == "$(date -d "@${maintenant}" +%F)" ]]; then
        echo ""
    elif [[ "$j" == "$(date -d "@$(( maintenant + 86400 ))" +%F)" ]]; then
        echo "demain "
    else
        echo "le $(date -d "@$1" +%d/%m) "
    fi
}

# Description d'un créneau : sentiers <niveau> <quand> (pic …)
decrire_creneau() {
    local debut=$1 fin=$2 hmax=$3 tmax=$4 niveau quand avance
    niveau="à la limite"
    awk -v h="$hmax" -v s="$seuil_critique" 'BEGIN { exit !(h >= s) }' && niveau="impraticables"
    if (( debut <= maintenant )); then
        quand="jusqu'à $(date -d "@${fin}" +%Hh%M)"
    elif (( debut - maintenant <= horizon * 60 )); then
        avance=$(( (debut - maintenant + 59) / 60 ))
        (( avance >= 60 )) && avance=$(printf "%d h %02d" $(( avance / 60 )) $(( avance % 60 ))) || avance="${avance} min"
        quand="dans ${avance}, $(jour_relatif "$debut")de $(date -d "@${debut}" +%Hh%M) à $(date -d "@${fin}" +%Hh%M)"
    else
        quand="$(jour_relatif "$debut")de $(date -d "@${debut}" +%Hh%M) à $(date -d "@${fin}" +%Hh%M)"
    fi
    echo "sentiers ${niveau} ${quand} (pic $(printf "%.2f" "$hmax") m vers $(date -d "@${tmax}" +%Hh%M))"
}

details=()
prochain=""
hauteur_max_prevue=0
nb=0
while IFS=$'\x1f' read -r debut fin hmax tmax dedans; do
    [[ -z "$debut" ]] && continue
    if [[ "$dedans" == "1" ]]; then
        (( nb++ ))
        details+=("$(decrire_creneau "$debut" "$fin" "$hmax" "$tmax")")
        awk -v h="$hmax" -v m="$hauteur_max_prevue" 'BEGIN { exit !(h > m) }' && hauteur_max_prevue=$(printf "%.2f" "$hmax")
    elif [[ -z "$prochain" ]]; then
        prochain="Prochaine marée haute : $(decrire_creneau "$debut" "$fin" "$hmax" "$tmax")"
    fi
done <<< "$creneaux"
[[ -z "$prochain" ]] && prochain="Aucune marée au-dessus de ${seuil} m d'ici 3 jours"

(( nb > 0 && etat == OK )) && etat=$WARNING
perfdata="'pic_prevu'=${hauteur_max_prevue}m;${seuil};${seuil_critique};0 'creneaux'=${nb};;;0${hauteur_amont:+ 'amont'=${hauteur_amont}m;${etiage};;0} 'correction_crue'=${correction}m;;;0"
sortie=$(printf '%s / ' "${details[@]}")
sortie=${sortie% / }
seuils="limite ${seuil} m, impraticables à ${seuil_critique} m"

case $etat in
    2) echo "CRITICAL - Sentiers impraticables MAINTENANT (au-dessus de ${seuil_critique} m)${mesure}. ${sortie:-$prochain}${amont_texte} | ${perfdata}" ;;
    1) if [[ -n "$sortie" ]]; then
           echo "WARNING - Marée haute : ${sortie} (${seuils})${mesure}${amont_texte} | ${perfdata}"
       else
           echo "WARNING - Sentiers à la limite MAINTENANT (au-dessus de ${seuil} m)${mesure}. ${prochain}${amont_texte} | ${perfdata}"
       fi ;;
    *) echo "OK - Sentiers praticables pour au moins ${horizon} min${mesure}. ${prochain} (${seuils})${amont_texte} | ${perfdata}" ;;
esac
exit "$etat"
