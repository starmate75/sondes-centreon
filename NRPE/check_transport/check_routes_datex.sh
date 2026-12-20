#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_routes_datex.sh
# Description : Événements en cours sur le réseau routier national non
#               concédé (routes nationales gérées par les DIR) autour d'un
#               point, d'après le flux DATEX II public de Bison Futé (tipi,
#               sans clé, ~4,5 Mo). Un événement est retenu s'il est actif
#               et situé à moins de -R km ; -r restreint à certaines routes
#               (numéros sans zéros, N165 et non N0165 comme dans DATEX).
#               Route coupée ou accident → CRITICAL ; bouchon, obstacle,
#               intempérie, dégât, bretelle fermée → WARNING ; chantier,
#               voie neutralisée, limitation de vitesse, déviation → listé,
#               OK (les chantiers durent des mois).
# Date        : 2026-10-09
# Version     : 1.1
# Usage       : ./check_routes_datex.sh -l <lat,lon> [-R <km>] [-r <regex_routes>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Routes nationales à moins de 20 km de Quimperlé :
#   ./check_routes_datex.sh -l 47.8725,-3.5547
#
#   Seulement la RN165 et la RN24, sur 40 km :
#   ./check_routes_datex.sh -l 47.8725,-3.5547 -R 40 -r 'N165|N24'
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_routes_datex.sh -l "$_HOSTPOSITION$" -R "$_SERVICERAYON$" -r "$_SERVICEROUTES$"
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
readonly FLUX="http://tipi.bison-fute.gouv.fr/bison-fute-ouvert/publicationsDIR/Evenementiel-DIR/grt/RRN/content.xml"
readonly AGE_FLUX_MAX=7200
export LC_ALL=C

afficher_aide() {
    echo "Usage : $(basename "$0") -l <lat,lon> [-R <km>] [-r <regex_routes>] [-t <timeout>]"
    echo ""
    echo "  -l  Position du centre, latitude,longitude (obligatoire)"
    echo "  -R  Rayon en km (défaut: 20)"
    echo "  -r  Routes retenues, ex. N165 ou 'N165|N24' (défaut: toutes)"
    echo "  -t  Timeout du téléchargement en secondes (défaut: 60)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

position=""
rayon=20
routes=""
timeout=60

while getopts "l:R:r:t:h" opt; do
    case $opt in
        l) position="$OPTARG" ;;
        R) rayon="${OPTARG:-$rayon}" ;;
        r) routes="$OPTARG" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$position" =~ ^(-?[0-9.]+),(-?[0-9.]+)$ ]] || { echo "UNKNOWN - Position manquante ou invalide (-l latitude,longitude)"; exit $UNKNOWN; }
latitude=${BASH_REMATCH[1]}
longitude=${BASH_REMATCH[2]}
command -v gawk &>/dev/null || { echo "UNKNOWN - gawk est requis"; exit $UNKNOWN; }

fichier=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$fichier"' EXIT
code_http=$(curl -s --max-time "$timeout" -o "$fichier" -w '%{http_code}' "$FLUX" 2>/dev/null)
code=$?
[[ $code -ne 0 ]] && { echo "UNKNOWN - Flux Bison Futé injoignable (curl exit ${code})"; exit $UNKNOWN; }
[[ "$code_http" != "200" ]] && { echo "UNKNOWN - Flux Bison Futé : réponse HTTP ${code_http}"; exit $UNKNOWN; }

# Une ligne par situation retenue : gravité<US>route<US>distance_km<US>libellé
# (gravité 2 = coupure/accident, 1 = gêne, 0 = information) ; plus
# "PUBLICATION<US>epoch".
resultat=$(gawk -v RS='<' -v lat0="$latitude" -v lon0="$longitude" -v rayon="$rayon" \
    -v filtre="$routes" -v maintenant="$(date +%s)" '
    function epoch(iso,    d, t, z) {
        if (!match(iso, /^([0-9]+)-([0-9]+)-([0-9]+)T([0-9]+):([0-9]+):([0-9]+)/, d)) return 0
        t = mktime(d[1] " " d[2] " " d[3] " " d[4] " " d[5] " " d[6], 1)
        if (match(iso, /([+-])([0-9]{2}):([0-9]{2})$/, z)) t -= (z[1] == "-" ? -1 : 1) * (z[2] * 3600 + z[3] * 60)
        return t
    }
    function distance(la1, lo1, la2, lo2,    r, a) {
        r = atan2(0, -1) / 180
        a = sin((la2 - la1) * r / 2) ^ 2 + cos(la1 * r) * cos(la2 * r) * sin((lo2 - lo1) * r / 2) ^ 2
        return 12742 * atan2(sqrt(a), sqrt(1 - a))
    }
    function debut_situation() { grav = 0; route = ""; la = ""; lo = ""; desc = ""; sens = ""; communes = ""; actif = 0; natures = ""; fin_max = 0; delete vu }
    function nature(libelle) { if (!(libelle in vu)) { vu[libelle] = 1; natures = natures (natures == "" ? "" : ", ") libelle } }
    function fin_situation(    d, libelle) {
        if (la == "" || !actif) return
        route = gensub(/^([A-Z]+)0+/, "\\1", 1, route)
        if (filtre != "" && route !~ ("^(" filtre ")$")) return
        d = distance(lat0, lon0, la, lo)
        if (d > rayon) return
        libelle = (sens != "" ? "(" sens ") " : "") (communes != "" ? communes " : " : "") (natures != "" ? natures : "événement")
        if (fin_max > 0) libelle = libelle " jusqu\047au " strftime("%d/%m %Hh%M", fin_max)
        if (desc != "" && desc !~ /^(Arrêté|Point particulier|La mesure)/) libelle = libelle " — " substr(desc, 1, 100)
        gsub(/[\t\r\n]+/, " ", libelle); gsub(/  +/, " ", libelle); gsub(/\|/, "/", libelle)
        printf "%d\037%s\037%.0f\037%s\n", grav, route, d, libelle
    }
    function niveau(n) { if (n > grav) grav = n }
    {
        n = index($0, ">"); balise = substr($0, 1, n - 1); texte = substr($0, n + 1)
        if (balise ~ /^\//) { fermeture = 1; balise = substr(balise, 2) } else fermeture = 0
        sub(/ .*/, "", balise); sub(/^[a-zA-Z0-9]+:/, "", balise)
        gsub(/&apos;/, "\047", texte); gsub(/&quot;/, "\"", texte); gsub(/&lt;/, "<", texte); gsub(/&gt;/, ">", texte); gsub(/&amp;/, "\\&", texte)
        brut = substr($0, 1, n - 1)
    }
    balise == "publicationTime" && !fermeture && !pub { pub = 1; print "PUBLICATION\037" epoch(texte) }
    balise == "situation" && !fermeture { debut_situation(); next }
    balise == "situation" && fermeture { fin_situation(); next }
    balise == "situationRecord" && !fermeture {
        if (match(brut, /type="[a-zA-Z0-9]+:([A-Za-z]+)"/, m)) {
            t = m[1]
            if (t == "Accident") { niveau(2); nature("ACCIDENT") }
            else if (t == "VehicleObstruction") { niveau(1); nature("véhicule sur la voie") }
            else if (t == "GeneralObstruction") { niveau(1); nature("obstacle") }
            else if (t == "EnvironmentalObstruction") { niveau(1); nature("obstacle naturel") }
            else if (t == "InfrastructureDamageObstruction") { niveau(1); nature("chaussée endommagée") }
            else if (t == "WeatherRelatedRoadConditions") { niveau(1); nature("intempérie") }
            else if (t ~ /Works$/) nature("travaux")
            else if (t == "SpeedManagement") nature("vitesse limitée")
            else if (t == "PublicEvent") nature("manifestation")
        }
        rec_debut = ""; rec_fin = ""; rec_statut = ""
        next }
    balise == "situationRecord" && fermeture {
        if (rec_fin != "" && epoch(rec_fin) > fin_max) fin_max = epoch(rec_fin)
        if (rec_statut == "active" || (rec_statut != "suspended" && (rec_debut == "" || epoch(rec_debut) <= maintenant) && (rec_fin == "" || epoch(rec_fin) >= maintenant))) actif = 1
        next }
    fermeture { next }
    balise == "validityStatus" { rec_statut = texte }
    balise == "overallStartTime" { rec_debut = texte }
    balise == "overallEndTime" { rec_fin = texte }
    balise == "roadNumber" && route == "" { route = texte }
    balise == "latitude" && la == "" { la = texte }
    balise == "longitude" && lo == "" { lo = texte }
    balise == "roadOrCarriagewayOrLaneManagementType" {
        if (texte == "roadClosed") { niveau(2); nature("ROUTE COUPÉE") }
        else if (texte == "laneClosures") nature("voie neutralisée")
        else if (texte == "singleAlternateLineTraffic") nature("circulation alternée")
        else if (texte == "contraflow") nature("basculement de chaussée")
        else if (texte == "narrowLanes") nature("voies rétrécies")
    }
    balise == "reroutingManagementType" {
        if (texte == "doNotUseEntry") { niveau(1); nature("entrée fermée") }
        else if (texte == "doNotUseExit") { niveau(1); nature("sortie fermée") }
        else if (texte ~ /Diversion$/) nature("déviation")
    }
    balise == "abnormalTrafficType" { niveau(1); nature("bouchon") }
    balise == "value" { dernier_texte = texte }
    balise == "commentType" {
        if (texte == "description" && desc == "") desc = dernier_texte
        if (texte == "locationDescriptor" && sens == "" && dernier_texte ~ /^De .* vers /) sens = dernier_texte
    }
    balise == "tpegOtherPointDescriptorType" && texte == "townName" {
        if (index(" – " communes " – ", " – " dernier_texte " – ") == 0 && split(communes, x, " – ") < 2)
            communes = communes (communes == "" ? "" : " – ") dernier_texte
    }
' "$fichier" 2>/dev/null)

publication=$(grep -m1 '^PUBLICATION' <<< "$resultat" | cut -d$'\x1f' -f2)
[[ -z "$publication" ]] && { echo "UNKNOWN - Flux DATEX II illisible (pas de publicationTime)"; exit $UNKNOWN; }
(( $(date +%s) - publication > AGE_FLUX_MAX )) && { echo "UNKNOWN - Flux Bison Futé figé depuis $(( ($(date +%s) - publication) / 60 )) min"; exit $UNKNOWN; }

etat=$OK
nb=0
nb_graves=0
details=()
while IFS=$'\x1f' read -r gravite route distance libelle; do
    [[ -z "$gravite" ]] && continue
    (( nb++ ))
    case $gravite in
        2) marque="[COUPÉ/ACCIDENT] "; (( nb_graves++ )) ;;
        1) marque="[GÊNE] "; (( nb_graves++ )) ;;
        *) marque="" ;;
    esac
    (( gravite > etat )) && etat=$gravite
    details+=("${marque}${route} à ${distance} km : ${libelle}")
done <<< "$(grep -v '^PUBLICATION' <<< "$resultat" | sort -t$'\x1f' -k1,1nr -k3,3n)"

portee="${rayon} km${routes:+, routes ${routes}}"
perfdata="'evenements'=${nb};;;0 'evenements_genants'=${nb_graves};;;0"
if (( nb == 0 )); then
    echo "OK - Aucun événement sur les routes nationales à ${portee} | ${perfdata}"
    exit $OK
fi
case $etat in
    2) libelle_etat="CRITICAL" ;;
    1) libelle_etat="WARNING" ;;
    *) libelle_etat="OK" ;;
esac
sortie=$(printf '%s / ' "${details[@]}")
echo "${libelle_etat} - ${nb} événement(s) à ${portee} : ${sortie% / } | ${perfdata}"
exit "$etat"
