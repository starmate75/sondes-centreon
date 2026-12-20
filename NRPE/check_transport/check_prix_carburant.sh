#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_prix_carburant.sh
# Description : Prix le plus bas d'un carburant autour d'un point (flux
#               instantané officiel prix-carburants, data.economie.gouv.fr,
#               sans clé), avec la station qui le pratique. Les prix
#               affichés depuis plus de 7 jours sont écartés : une station
#               qui ne met plus à jour fausserait le minimum. Sans -w/-c,
#               sonde d'information (toujours OK) qui trace le prix.
#               -I : seulement les stations listées (id du flux=nom affiché),
#               à la place de la recherche par rayon ; le prix de chacune est
#               affiché, du moins cher au plus cher ; un prix de plus de 7
#               jours est signalé, pas écarté.
# Date        : 2026-10-09
# Version     : 1.6
# Usage       : ./check_prix_carburant.sh -l <lat,lon> [-r <km>] | -I <id=nom,…> [-C <carburant>] [-w <€>] [-c <€>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Gazole à moins de 10 km de Quimperlé :
#   ./check_prix_carburant.sh -l 47.8725,-3.5547
#
#   SP95-E10 au Leclerc de Quimperlé et à la station TotalEnergies de Kerfleury :
#   ./check_prix_carburant.sh -I "29300002=Leclerc Quimperlé,56520005=Total Kerfleury" -C e10
#
#   E10 à moins de 15 km, alerte au-dessus de 2,20 € puis 2,40 € :
#   ./check_prix_carburant.sh -l 47.8725,-3.5547 -r 15 -C e10 -w 2.20 -c 2.40
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_prix_carburant.sh -l "$_HOSTPOSITION$" -r "$_SERVICERAYON$" -I "$_SERVICESTATIONS$" -C "$_SERVICECARBURANT$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly API="https://data.economie.gouv.fr/api/explore/v2.1/catalog/datasets/prix-des-carburants-en-france-flux-instantane-v2/records"
readonly AGE_PRIX_MAX=604800
export LC_ALL=C

afficher_aide() {
    echo "Usage : $(basename "$0") -l <lat,lon> [-r <km>] | -I <id=nom,…> [-C <carburant>] [-w <€>] [-c <€>] [-t <timeout>]"
    echo ""
    echo "  -l  Position du centre de recherche, latitude,longitude (obligatoire)"
    echo "  -r  Rayon de recherche en km (défaut: 10)"
    echo "  -I  Stations suivies, « id=nom » séparés par des virgules (id du flux prix-carburants) ;"
    echo "      remplace -l et -r"
    echo "  -C  Carburant : gazole, e10, sp95, sp98, e85, gplc (défaut: gazole)"
    echo "  -w  Seuil WARNING en € par litre (défaut: aucun)"
    echo "  -c  Seuil CRITICAL en € par litre (défaut: aucun)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

position=""
stations=""
rayon=10
carburant="gazole"
seuil_warning=""
seuil_critical=""
timeout=20

while getopts "l:r:I:C:w:c:t:h" opt; do
    case $opt in
        l) position="$OPTARG" ;;
        r) rayon="${OPTARG:-$rayon}" ;;
        I) stations="$OPTARG" ;;
        C) carburant="${OPTARG:-$carburant}"; carburant="${carburant,,}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

if [[ -z "$stations" ]]; then
    [[ "$position" =~ ^(-?[0-9.]+),(-?[0-9.]+)$ ]] || { echo "UNKNOWN - Position manquante ou invalide (-l latitude,longitude)"; exit $UNKNOWN; }
    latitude=${BASH_REMATCH[1]}
    longitude=${BASH_REMATCH[2]}
fi
[[ "$carburant" =~ ^(gazole|e10|sp95|sp98|e85|gplc)$ ]] || { echo "UNKNOWN - Carburant inconnu : ${carburant} (gazole, e10, sp95, sp98, e85, gplc)"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

# Noms affichés à la pompe (le SP95 du flux officiel est le SP95-E5)
case $carburant in
    gazole) nom_carburant="Gazole" ;;
    e10)    nom_carburant="SP95-E10" ;;
    sp95)   nom_carburant="SP95-E5" ;;
    sp98)   nom_carburant="SP98" ;;
    e85)    nom_carburant="E85" ;;
    gplc)   nom_carburant="GPLc" ;;
esac

# ── Mode stations listées
if [[ -n "$stations" ]]; then
    declare -A nom_station=()
    ordre=()
    IFS=',' read -ra paires <<< "$stations"
    for paire in "${paires[@]}"; do
        id=${paire%%=*}; id=${id// /}
        [[ "$id" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Station invalide : « ${paire} » (id=nom)"; exit $UNKNOWN; }
        nom=${paire#*=}; [[ "$paire" != *=* ]] && nom="station ${id}"
        nom_station[$id]=$(sed 's/^ *//; s/ *$//' <<< "$nom")
        ordre+=("$id")
    done
    json=$(curl -s -G --max-time "$timeout" "$API" \
        --data-urlencode "where=id in ($(IFS=,; echo "${ordre[*]}"))" \
        --data-urlencode "select=id,${carburant}_prix,${carburant}_maj" --data-urlencode "limit=100" 2>/dev/null)
    code=$?
    [[ $code -ne 0 || -z "$json" ]] && { echo "UNKNOWN - API prix-carburants injoignable (curl exit ${code})"; exit $UNKNOWN; }
    jq -e '.results' <<< "$json" &>/dev/null || { echo "UNKNOWN - Réponse de l'API inattendue : $(jq -r '.message // "JSON invalide"' <<< "$json" 2>/dev/null | head -c 200)"; exit $UNKNOWN; }

    # TZ=UTC : jq 1.6 (Debian 12) décale fromdateiso8601 d'une heure en heure d'été
    lignes=$(TZ=UTC jq -r --arg c "$carburant" '.results[] | [(.id | tostring), (.[$c + "_prix"] // ""), (.[$c + "_maj"] // "" | if . == "" then "" else sub("\\+00:00$"; "Z") | fromdateiso8601 end)] | map(tostring) | join("\u001f")' <<< "$json" 2>/dev/null)
    declare -A prix_station=() maj_station=()
    while IFS=$'\x1f' read -r id p m; do
        [[ -z "$id" ]] && continue
        prix_station[$id]=$p; maj_station[$id]=$m
    done <<< "$lignes"

    maintenant=$(date +%s)
    details=()
    perf_stations=""
    meilleur=""; meilleur_nom=""; somme=0; nb=0
    for id in "${ordre[@]}"; do
        p=${prix_station[$id]:-}
        if [[ -z "$p" ]]; then
            details+=("9999"$'\x1f'"${nom_station[$id]} : pas de ${nom_carburant}")
            continue
        fi
        p=$(printf '%.3f' "$p")
        ancien=""
        m=${maj_station[$id]:-0}
        (( maintenant - m > AGE_PRIX_MAX )) && ancien=" (prix du $(date -d "@${m}" +%d/%m))"
        details+=("${p}"$'\x1f'"${nom_station[$id]} ${p} €${ancien}")
        perf_stations+=" 'prix_${id}'=${p};;;0"
        somme=$(awk -v s="$somme" -v p="$p" 'BEGIN { print s + p }'); (( nb++ ))
        if [[ -z "$meilleur" ]] || awk -v p="$p" -v b="$meilleur" 'BEGIN { exit !(p < b) }'; then meilleur=$p; meilleur_nom=${nom_station[$id]}; fi
    done
    [[ -z "$meilleur" ]] && { echo "UNKNOWN - Aucun prix ${nom_carburant} pour les stations suivies : $(printf '%s\n' "${details[@]}" | cut -d$'\x1f' -f2- | paste -sd/ - | sed 's|/| / |g')"; exit $UNKNOWN; }
    moyenne=$(awk -v s="$somme" -v n="$nb" 'BEGIN { printf "%.3f", s / n }')
    etat=$(awk -v p="$meilleur" -v w="$seuil_warning" -v c="$seuil_critical" 'BEGIN { print (c != "" && p >= c) ? 2 : (w != "" && p >= w) ? 1 : 0 }')
    case $etat in
        2) libelle="CRITICAL" ;;
        1) libelle="WARNING" ;;
        *) libelle="OK" ;;
    esac
    # Du moins cher au plus cher ; sans prix en dernier
    liste=$(printf '%s\n' "${details[@]}" | sort -t$'\x1f' -k1,1g -s | cut -d$'\x1f' -f2- | paste -sd'|' - | sed 's/|/ \/ /g')
    echo "${libelle} - ${nom_carburant} : ${liste} | '${carburant}_min'=${meilleur};${seuil_warning};${seuil_critical};0 '${carburant}_moyen'=${moyenne};;;0 'stations'=${nb};;;0${perf_stations}"
    exit "$etat"
fi

json=$(curl -s -G --max-time "$timeout" "$API" \
    --data-urlencode "where=within_distance(geom, geom'POINT(${longitude} ${latitude})', ${rayon}km) and ${carburant}_prix is not null" \
    --data-urlencode "select=ville,adresse,${carburant}_prix,${carburant}_maj" \
    --data-urlencode "limit=100" 2>/dev/null)
code=$?
[[ $code -ne 0 || -z "$json" ]] && { echo "UNKNOWN - API prix-carburants injoignable (curl exit ${code})"; exit $UNKNOWN; }
jq -e '.results' <<< "$json" &>/dev/null || { echo "UNKNOWN - Réponse de l'API inattendue : $(jq -r '.message // "JSON invalide"' <<< "$json" 2>/dev/null | head -c 200)"; exit $UNKNOWN; }

# Ligne : prix<US>ville<US>adresse<US>nb_stations_retenues<US>nb_écartées
# TZ=UTC : jq 1.6 (Debian 12) décale fromdateiso8601 d'une heure en heure d'été
resultat=$(TZ=UTC jq -r --arg c "$carburant" --argjson age "$AGE_PRIX_MAX" '
    (now - $age) as $limite |
    [.results[] | select(.[$c + "_maj"] != null)
        | . + {epoch: (.[$c + "_maj"] | sub("\\+00:00$"; "Z") | fromdateiso8601)}] as $toutes |
    [$toutes[] | select(.epoch >= $limite)] as $fraiches |
    if ($fraiches | length) == 0 then "AUCUNE\u001f\($toutes | length)"
    else ($fraiches | min_by(.[$c + "_prix"])) as $m |
        "\($m[$c + "_prix"])\u001f\($m.ville)\u001f\($m.adresse)\u001f\($fraiches | length)\u001f\(($toutes | length) - ($fraiches | length))\u001f\($fraiches | map(.[$c + "_prix"]) | add / length)"
    end
' <<< "$json" 2>/dev/null)
[[ -z "$resultat" ]] && { echo "UNKNOWN - Réponse de l'API illisible"; exit $UNKNOWN; }

if [[ "$resultat" == AUCUNE* ]]; then
    echo "UNKNOWN - Aucun prix ${carburant} de moins de 7 jours à ${rayon} km ($(cut -d$'\x1f' -f2 <<< "$resultat") station(s) au prix ancien)"
    exit $UNKNOWN
fi
IFS=$'\x1f' read -r prix ville adresse nb_stations nb_ecartees moyenne <<< "$resultat"

prix=$(printf '%.3f' "$prix")
moyenne=$(printf '%.3f' "$moyenne")
ecartees=""
(( nb_ecartees > 0 )) && ecartees=", ${nb_ecartees} au prix de plus de 7 jours écartée(s)"
perfdata="'${carburant}_min'=${prix};${seuil_warning};${seuil_critical};0 '${carburant}_moyen'=${moyenne};;;0 'stations'=${nb_stations};;;0"

etat=$(awk -v p="$prix" -v w="$seuil_warning" -v c="$seuil_critical" 'BEGIN { print (c != "" && p >= c) ? 2 : (w != "" && p >= w) ? 1 : 0 }')
case $etat in
    2) libelle="CRITICAL" ;;
    1) libelle="WARNING" ;;
    *) libelle="OK" ;;
esac
echo "${libelle} - ${nom_carburant} au plus bas à ${prix} €/L : ${ville}, ${adresse} (moyenne ${moyenne} € sur ${nb_stations} station(s) à ${rayon} km${ecartees}) | ${perfdata}"
exit "$etat"
