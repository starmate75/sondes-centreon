#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_passages_gtfs.sh
# Description : Prochains passages d'une ligne de bus à un arrêt, par sens :
#               horaires théoriques du GTFS statique (zip mis en cache 24 h
#               dans /var/tmp), corrigés par le flux temps réel GTFS-RT
#               TripUpdates s'il est fourni (retard, course supprimée, arrêt
#               non desservi). Une course supprimée ou un retard d'au moins
#               -w minutes parmi les passages affichés → WARNING.
#               Hors service (nuit, dimanche, vacances), les premiers passages
#               du prochain jour de service sont affichés, jusqu'à J+7.
# Date        : 2026-12-22
# Version     : 1.7
# Usage       : ./check_passages_gtfs.sh -g <url_zip_gtfs> -l <route_id> -s <stop_ids> [-r <url_gtfs_rt>] [-n <nb>] [-w <min>] [-P <fichier_proto>] [-t <timeout>]
# =============================================================================
# PRÉREQUIS (une fois par poller) :
#
#   protoc (décodage du flux protobuf) :
#   sudo apt install -y protobuf-compiler          # Debian / Ubuntu
#   sudo dnf install -y protobuf-compiler          # RHEL / CentOS Stream
#
#   Répertoire du schéma GTFS-RT et schéma officiel :
#   sudo install -d -o root -g root -m 755 /var/cache/centreon/gtfs
#   sudo curl -sfL -o /var/cache/centreon/gtfs/gtfs-realtime.proto https://raw.githubusercontent.com/google/transit/master/gtfs-realtime/proto/gtfs-realtime.proto && sudo chmod 644 /var/cache/centreon/gtfs/gtfs-realtime.proto
#
# EXEMPLES D'UTILISATION :
#
#   Ligne K des bus TBK à l'arrêt Gare, 3 passages par sens, avec temps réel :
#   ./check_passages_gtfs.sh -g https://s3.eu-west-1.amazonaws.com/files.orchestra.ratpdev.com/networks/tbk/exports/export-pan.zip -l K -s quigare1,quigare2 -r https://pysae.com/api/v2/groups/quimperle/gtfs-rt
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_passages_gtfs.sh -g "$_SERVICEGTFS$" -l "$_SERVICELIGNE$" -s "$_SERVICEARRETS$" -r "$_SERVICEFLUXTEMPSREEL$" -n "$_SERVICENOMBRE$" -w "$_SERVICEWARNING$"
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
readonly SCHEMA_GTFS_RT="/var/cache/centreon/gtfs/gtfs-realtime.proto"
readonly REP_CACHE="/var/tmp"
readonly AGE_CACHE_MAX=86400
readonly JOURS=("" lun. mar. mer. jeu. ven. sam. dim.)

afficher_aide() {
    echo "Usage : $(basename "$0") -g <url_zip_gtfs> -l <route_id> -s <stop_ids> [-r <url_gtfs_rt>] [-n <nb>] [-w <min>] [-P <fichier_proto>] [-t <timeout>]"
    echo ""
    echo "  -g  URL du GTFS statique (zip) du réseau (obligatoire)"
    echo "  -l  route_id de la ligne (obligatoire)"
    echo "  -s  stop_id de l'arrêt, un par sens, séparés par des virgules (obligatoire)"
    echo "  -r  URL du flux temps réel GTFS-RT TripUpdates (défaut: aucun, horaires théoriques)"
    echo "  -n  Nombre de passages affichés par sens (défaut: 3)"
    echo "  -w  Retard WARNING en minutes (défaut: 10)"
    echo "  -P  Schéma gtfs-realtime.proto (défaut: ${SCHEMA_GTFS_RT})"
    echo "  -t  Timeout des téléchargements en secondes (défaut: 30)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Le zip GTFS change rarement (quelques fois par an) : il est extrait dans un
# cache propre à son URL et rafraîchi une fois par jour ; en cas d'échec du
# téléchargement, la version précédente reste utilisée.
preparer_gtfs() {
    local cle zip
    cle=$(md5sum <<< "$url_gtfs" | cut -c1-12)
    rep_gtfs="${REP_CACHE}/gtfs_${cle}"
    zip="${rep_gtfs}.zip"
    if [[ ! -s "$zip" ]] || (( $(date +%s) - $(stat -c %Y "$zip") > AGE_CACHE_MAX )); then
        if curl -sfL --max-time "$timeout" -o "${zip}.$$" "$url_gtfs" 2>/dev/null \
            && unzip -tq "${zip}.$$" &>/dev/null; then
            mv -f "${zip}.$$" "$zip"
            rm -rf "${rep_gtfs}.nouveau"
            unzip -oq "$zip" trips.txt stop_times.txt calendar.txt calendar_dates.txt -d "${rep_gtfs}.nouveau" 2>/dev/null
            rm -rf "$rep_gtfs" && mv "${rep_gtfs}.nouveau" "$rep_gtfs"
        else
            rm -f "${zip}.$$"
        fi
    fi
    [[ -s "${rep_gtfs}/stop_times.txt" && -s "${rep_gtfs}/trips.txt" ]]
}

url_gtfs=""
ligne=""
arrets=""
url_rt=""
nombre=3
seuil_warning=10
proto="${SCHEMA_GTFS_RT}"
timeout=30

while getopts "g:l:s:r:n:w:P:t:h" opt; do
    case $opt in
        g) url_gtfs="$OPTARG" ;;
        l) ligne="$OPTARG" ;;
        s) arrets="$OPTARG" ;;
        r) url_rt="$OPTARG" ;;
        n) nombre="${OPTARG:-$nombre}" ;;
        w) seuil_warning="${OPTARG:-$seuil_warning}" ;;
        P) proto="${OPTARG:-$proto}" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$url_gtfs" ]] && { echo "UNKNOWN - URL du GTFS statique manquante (-g)"; exit $UNKNOWN; }
[[ -z "$ligne" ]] && { echo "UNKNOWN - route_id de la ligne manquant (-l)"; exit $UNKNOWN; }
[[ -z "$arrets" ]] && { echo "UNKNOWN - stop_id de l'arrêt manquant (-s)"; exit $UNKNOWN; }
for outil in gawk unzip md5sum; do
    command -v "$outil" &>/dev/null || { echo "UNKNOWN - ${outil} est requis"; exit $UNKNOWN; }
done

preparer_gtfs || { echo "UNKNOWN - GTFS statique indisponible (téléchargement ou extraction impossible)"; exit $UNKNOWN; }

# ── Temps réel : trip_id<US>stop_id<US>stop_sequence<US>retard_s<US>heure_epoch<US>statut
temps_reel=""
mention_rt=""
if [[ -n "$url_rt" ]]; then
    if ! command -v protoc &>/dev/null || [[ ! -r "$proto" ]]; then
        mention_rt=" — temps réel ignoré : protoc ou schéma absent"
    else
        brut=$(curl -sfL --max-time $(( SECONDS + timeout > 50 ? (SECONDS < 49 ? 50 - SECONDS : 1) : timeout )) "$url_rt" 2>/dev/null \
            | protoc --proto_path="$(dirname "$proto")" --decode=transit_realtime.FeedMessage "$(basename "$proto")" 2>/dev/null)
        if [[ -z "$brut" ]]; then
            mention_rt=" — temps réel indisponible"
        else
            temps_reel=$(gawk '
                function ouvrir(nom) { pile[++prof] = nom }
                /\{$/ { ouvrir($1)
                        if ($1 == "trip_update") { trip = ""; statut_course = ""; retard_course = "" }
                        if ($1 == "stop_time_update") { arret = ""; seq = ""; retard = ""; heure = ""; statut = "" }
                        next }
                /^ *\}$/ {
                    if (pile[prof] == "stop_time_update")
                        printf "%s\037%s\037%s\037%s\037%s\037%s\n", trip, arret, seq, retard, heure, statut
                    if (pile[prof] == "trip_update" && (statut_course == "CANCELED" || retard_course != ""))
                        printf "%s\037*\037\037%s\037\037%s\n", trip, retard_course, statut_course
                    prof--; next }
                { cle = $1; sub(/:$/, "", cle); valeur = $0; sub(/^ *[a-z_]+: */, "", valeur); gsub(/"/, "", valeur) }
                cle == "trip_id" && pile[prof] == "trip" { trip = valeur }
                cle == "schedule_relationship" && pile[prof] == "trip" { statut_course = valeur }
                cle == "delay" && pile[prof] == "trip_update" { retard_course = valeur }
                cle == "stop_id" && pile[prof] == "stop_time_update" { arret = valeur }
                cle == "stop_sequence" && pile[prof] == "stop_time_update" { seq = valeur }
                cle == "schedule_relationship" && pile[prof] == "stop_time_update" { statut = valeur }
                cle == "delay" && pile[prof] ~ /^(arrival|departure)$/ && (retard == "" || pile[prof] == "departure") { retard = valeur }
                cle == "time" && pile[prof] ~ /^(arrival|departure)$/ && (heure == "" || pile[prof] == "departure") { heure = valeur }
            ' <<< "$brut")
        fi
    fi
fi

# ── Passages théoriques d'hier (horaires après minuit) à J+7 : le samedi soir
# après le dernier bus, une ligne sans service le dimanche n'a aucun passage
# avant le lundi ; une fenêtre limitée au lendemain tombait alors en UNKNOWN
dates_jours=""; semaines=""; minuits=""
for decalage in -1 0 1 2 3 4 5 6 7; do
    dates_jours+="$(date -d "today ${decalage} days" +%Y%m%d) "
    semaines+="$(date -d "today ${decalage} days" +%u) "
    minuits+="$(date -d "$(date -d "today ${decalage} days" +%F) 00:00" +%s) "
done

# Sortie : epoch_prévu<US>destination<US>sens<US>statut<US>retard_s
passages=$(gawk -v FPAT='([^,]*)|("[^"]*")' -v ligne="$ligne" -v arrets=",${arrets}," \
    -v liste_j="$dates_jours" -v liste_s="$semaines" -v liste_m="$minuits" -v maintenant="$(date +%s)" '
    BEGIN { nj = split(liste_j, jr, " "); split(liste_s, sem, " "); split(liste_m, mn, " ") }
    function nettoyer(v) { gsub(/^"|"$|\r/, "", v); return v }
    FNR == 1 { fichier++; delete col; for (i = 1; i <= NF; i++) col[nettoyer($i)] = i; next }
    # 1. calendar.txt : jours de la semaine et bornes
    fichier == 1 {
        sid = nettoyer($col["service_id"])
        split("monday tuesday wednesday thursday friday saturday sunday", noms, " ")
        for (k = 1; k <= nj; k++)
            if (jr[k] >= $col["start_date"] && jr[k] <= $col["end_date"] && $col[noms[sem[k]]] == 1) actif[sid, k] = 1
        next }
    # 2. calendar_dates.txt : ajouts (1) et retraits (2)
    fichier == 2 {
        sid = nettoyer($col["service_id"]); d = nettoyer($col["date"]); e = nettoyer($col["exception_type"])
        for (k = 1; k <= nj; k++)
            if (d == jr[k]) { if (e == 1) actif[sid, k] = 1; else delete actif[sid, k] }
        next }
    # 3. trips.txt : courses de la ligne
    fichier == 3 {
        if (nettoyer($col["route_id"]) != ligne) next
        t = nettoyer($col["trip_id"])
        service[t] = nettoyer($col["service_id"]); dest[t] = nettoyer($col["trip_headsign"]); sens[t] = nettoyer($col["direction_id"])
        next }
    # 4. stop_times.txt : passages à l arrêt
    fichier == 4 {
        t = nettoyer($col["trip_id"]); a = nettoyer($col["stop_id"])
        if (!(t in service) || !index(arrets, "," a ",")) next
        h = nettoyer($col["departure_time"]); if (h == "") h = nettoyer($col["arrival_time"])
        split(h, hms, ":"); secondes = hms[1] * 3600 + hms[2] * 60 + hms[3]
        for (k = 1; k <= nj; k++) {
            if (!((service[t], k) in actif)) continue
            e = mn[k] + secondes
            if (e >= maintenant - 60) printf "%d\037%s\037%s\037%s\037%s\037%s\n", e, dest[t], sens[t], t, a, nettoyer($col["stop_sequence"])
        }
    }
' "${rep_gtfs}/calendar.txt" "${rep_gtfs}/calendar_dates.txt" "${rep_gtfs}/trips.txt" "${rep_gtfs}/stop_times.txt" 2>/dev/null | sort -n)

[[ -z "$passages" ]] && { echo "UNKNOWN - Aucun passage de la ligne ${ligne} aux arrêts ${arrets} dans les 7 prochains jours (route_id ou stop_id faux, ou GTFS expiré)"; exit $UNKNOWN; }

# ── Fusion théorique + temps réel, n passages par sens
resultat=$(gawk -F'\037' -v n="$nombre" -v seuil=$(( seuil_warning * 60 )) '
    NR == FNR {
        # temps réel : trip arret seq retard heure statut
        if ($2 == "*") { course[$1] = $6; retard_course[$1] = $4; next }
        rt[$1, $2] = $4 "\037" $5 "\037" $6
        if ($3 != "") { nb[$1]++; rseq[$1, nb[$1]] = $3; rret[$1, nb[$1]] = $4 }
        next }
    {
        e = $1; dest = $2; s = $3; t = $4; a = $5; seq = $6
        if (vus[s] >= n) next
        etat = ""; retard = ""
        if (course[t] == "CANCELED") etat = "SUPPRIME"
        else if ((t, a) in rt) {
            split(rt[t, a], v, "\037")
            if (v[3] == "SKIPPED") etat = "SUPPRIME"
            else if (v[1] != "") retard = v[1]
            else if (v[2] != "") retard = v[2] - e
        } else {
            # retard propagé depuis le dernier arrêt mis à jour en amont
            meilleur = -1
            for (i = 1; i <= nb[t]; i++) if (rseq[t, i] + 0 <= seq + 0 && rseq[t, i] + 0 > meilleur) { meilleur = rseq[t, i] + 0; retard = rret[t, i] }
            if (retard == "" && retard_course[t] != "") retard = retard_course[t]
        }
        if (e + retard < systime() - 60 && etat == "") next
        vus[s]++
        printf "%s\037%s\037%d\037%s\037%s\n", s, dest, e, etat, retard
    }
' <(printf '%s\n' "${temps_reel:-}") <(printf '%s\n' "$passages"))

etat=$OK
nb_problemes=0
nb_rt=0
prochain=""
declare -A liste=() nom_sens=()
ordre=()
while IFS=$'\x1f' read -r sens destination epoch statut retard; do
    [[ -z "$epoch" ]] && continue
    [[ -z "${nom_sens[$sens]+x}" ]] && { ordre+=("$sens"); nom_sens[$sens]="$destination"; }
    heure=$(date -d "@${epoch}" '+%Hh%M')
    jour=""
    [[ "$(date -d "@${epoch}" +%F)" != "$(date +%F)" ]] && jour="${JOURS[$(date -d "@${epoch}" +%u)]} "
    if [[ "$statut" == "SUPPRIME" ]]; then
        texte="${jour}${heure} SUPPRIMÉ"; (( nb_problemes++ )); etat=$WARNING; (( nb_rt++ ))
    elif [[ -n "$retard" ]]; then
        (( nb_rt++ ))
        minutes=$(( retard / 60 ))
        if (( minutes >= 1 )); then texte="${jour}${heure} (+${minutes} min)"; else texte="${jour}${heure}"; fi
        (( minutes >= seuil_warning )) && { (( nb_problemes++ )); etat=$WARNING; }
        reel=$(( epoch + retard ))
        [[ -z "$prochain" || $reel -lt $prochain ]] && prochain=$reel
    else
        texte="${jour}${heure}"
        [[ -z "$prochain" || $epoch -lt $prochain ]] && prochain=$epoch
    fi
    liste[$sens]+="${liste[$sens]:+, }${texte}"
done <<< "$resultat"

details=()
for sens in "${ordre[@]}"; do
    details+=("→ ${nom_sens[$sens]} : ${liste[$sens]}")
done
sortie=$(printf '%s / ' "${details[@]}")

attente=0
[[ -n "$prochain" ]] && attente=$(( (prochain - $(date +%s)) / 60 ))
(( attente < 0 )) && attente=0
if [[ -n "$url_rt" && -z "$mention_rt" ]]; then
    (( nb_rt > 0 )) && mention_rt=" — temps réel"
fi
perfdata="'attente_prochain'=${attente}min;;;0 'passages_perturbes'=${nb_problemes};;;0"

libelle="OK"
(( etat == WARNING )) && libelle="WARNING"
echo "${libelle} - Ligne ${ligne} : ${sortie% / }${mention_rt} | ${perfdata}"
exit "$etat"
