#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_alertes_gtfs_rt.sh
# Description : Perturbations en cours d'un réseau de transport publiées en
#               GTFS-RT ServiceAlerts (flux protobuf, ex. bus TBK de
#               Quimperlé sur transport.data.gouv.fr). Décodage par protoc
#               avec le schéma officiel gtfs-realtime.proto, rangé dans
#               /var/cache/centreon/gtfs/. Seules les
#               alertes actives à l'heure du contrôle comptent :
#               service supprimé (NO_SERVICE) → CRITICAL ; service réduit,
#               retards importants, déviation → WARNING ; arrêt déplacé,
#               service modifié, autre → listé, OK. Les travaux de longue
#               durée (arrêts reportés pendant des mois) restent ainsi verts.
#               Période lue dans active_period ou impact_period (qui le
#               remplace dans les versions récentes de la norme).
#               -l et -s filtrent par ligne et par arrêt : une alerte est
#               gardée si elle vise l'une des lignes OU l'un des arrêts.
# Date        : 2026-10-09
# Version     : 1.4
# Usage       : ./check_alertes_gtfs_rt.sh -u <url_flux> [-l <lignes>] [-s <arrêts>] [-P <fichier_proto>] [-t <timeout>]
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
#   Toutes les lignes TBK :
#   ./check_alertes_gtfs_rt.sh -u https://proxy.transport.data.gouv.fr/resource/tbk-quimperle-communaute-gtfs-rt-alerts
#
#   Ligne K et arrêt Gare (route_id et stop_id du GTFS statique) :
#   ./check_alertes_gtfs_rt.sh -u https://proxy.transport.data.gouv.fr/resource/tbk-quimperle-communaute-gtfs-rt-alerts -l K -s quigare1,quigare2
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_alertes_gtfs_rt.sh -u "$_SERVICEFLUX$" -l "$_SERVICELIGNES$" -s "$_SERVICEARRETS$"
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
readonly AGE_FLUX_MAX=7200

afficher_aide() {
    echo "Usage : $(basename "$0") -u <url_flux> [-l <lignes>] [-s <arrêts>] [-P <fichier_proto>] [-t <timeout>]"
    echo ""
    echo "  -u  URL du flux GTFS-RT ServiceAlerts (obligatoire)"
    echo "  -l  route_id des lignes à suivre, séparés par des virgules (défaut: toutes)"
    echo "  -s  stop_id des arrêts à suivre, séparés par des virgules (défaut: tous)"
    echo "  -P  Schéma gtfs-realtime.proto (défaut: ${SCHEMA_GTFS_RT})"
    echo "  -t  Timeout du téléchargement en secondes (défaut: 30)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

url=""
lignes=""
arrets=""
proto="${SCHEMA_GTFS_RT}"
timeout=30

while getopts "u:l:s:P:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        l) lignes="$OPTARG" ;;
        s) arrets="$OPTARG" ;;
        P) proto="${OPTARG:-$proto}" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$url" ]] && { echo "UNKNOWN - URL du flux manquante (-u)"; exit $UNKNOWN; }
command -v protoc &>/dev/null || { echo "UNKNOWN - protoc est requis (paquet protobuf-compiler)"; exit $UNKNOWN; }
[[ -r "$proto" ]] || { echo "UNKNOWN - Schéma GTFS-RT illisible : ${proto}"; exit $UNKNOWN; }

fichier=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$fichier"' EXIT

code_http=$(curl -sL --max-time "$timeout" -o "$fichier" -w '%{http_code}' "$url" 2>/dev/null)
code=$?
[[ $code -ne 0 ]] && { echo "UNKNOWN - Flux GTFS-RT injoignable (curl exit ${code})"; exit $UNKNOWN; }
[[ "$code_http" != "200" ]] && { echo "UNKNOWN - Flux GTFS-RT : réponse HTTP ${code_http}"; exit $UNKNOWN; }

decode=$(protoc --proto_path="$(dirname "$proto")" --decode=transit_realtime.FeedMessage "$(basename "$proto")" < "$fichier" 2>/dev/null)
[[ -z "$decode" ]] && { echo "UNKNOWN - Flux illisible (pas un FeedMessage GTFS-RT)"; exit $UNKNOWN; }

# Sortie protoc texte : blocs imbriqués "nom {" … "}". Une ligne par alerte
# active : effet<US>lignes<US>titre<US>arrêts ; plus "HORODATAGE<US>epoch".
resultat=$(gawk -v maintenant="$(date +%s)" -v filtre=",${lignes}," -v filtre_arrets=",${arrets}," '
    function ouvrir(nom) { pile[++prof] = nom }
    function parent(n) { return pile[prof - n] }
    /\{$/ { nom = $1; ouvrir(nom)
            if (nom == "alert") { actif = 0; nb_periodes = 0; effet = "UNKNOWN_EFFECT"; titre = ""; routes = ""; stops = "" }
            if (nom ~ /^(active|impact)_period$/) { nb_periodes++; p_debut = 0; p_fin = 0 }
            next }
    /^ *\}$/ {
        if (pile[prof] ~ /^(active|impact)_period$/ && p_debut <= maintenant && (p_fin == 0 || p_fin >= maintenant)) actif = 1
        if (pile[prof] == "alert") {
            if (nb_periodes == 0) actif = 1
            garder = (filtre == ",," && filtre_arrets == ",,")
            n = split(routes, r, ",")
            for (i = 1; i <= n; i++) if (index(filtre, "," r[i] ",")) garder = 1
            n = split(stops, r, ",")
            for (i = 1; i <= n; i++) if (index(filtre_arrets, "," r[i] ",")) garder = 1
            if (actif && garder) printf "%s\037%s\037%s\037%s\n", effet, routes, titre, stops
        }
        prof--; next }
    { cle = $1; sub(/:$/, "", cle); valeur = $0; sub(/^ *[a-z_]+: */, "", valeur) }
    cle == "timestamp" && parent(0) == "header" { print "HORODATAGE\037" valeur }
    cle == "start" && pile[prof] ~ /^(active|impact)_period$/ { p_debut = valeur + 0 }
    cle == "end" && pile[prof] ~ /^(active|impact)_period$/ { p_fin = valeur + 0 }
    cle == "route_id" { gsub(/"/, "", valeur); routes = routes (routes == "" ? "" : ",") valeur }
    cle == "stop_id" { gsub(/"/, "", valeur); stops = stops (stops == "" ? "" : ",") valeur }
    cle == "effect" { effet = valeur }
    cle == "text" && parent(1) == "header_text" && titre == "" { titre = substr(valeur, 2, length(valeur) - 2) }
' <<< "$decode")

horodatage=$(grep -m1 '^HORODATAGE' <<< "$resultat" | cut -d$'\x1f' -f2)
if [[ -n "$horodatage" ]] && (( $(date +%s) - horodatage > AGE_FLUX_MAX )); then
    echo "UNKNOWN - Flux GTFS-RT non renouvelé depuis $(( ($(date +%s) - horodatage) / 3600 )) h"
    exit $UNKNOWN
fi

etat=$OK
nb_alertes=0
nb_graves=0
details=()
while IFS=$'\x1f' read -r effet routes titre stops; do
    [[ -z "$effet" ]] && continue
    (( nb_alertes++ ))
    # protoc échappe l'UTF-8 en octal (\303\251) : printf %b le restitue
    titre=$(printf '%b' "$(sed 's/\\\([0-7]\{3\}\)/\\0\1/g' <<< "$titre")")
    titre=${titre//\\\'/\'}
    titre=${titre//\\\"/\"}
    case $effet in
        NO_SERVICE) niveau=$CRITICAL; marque="[SUPPRIMÉ] " ;;
        REDUCED_SERVICE|SIGNIFICANT_DELAYS|DETOUR) niveau=$WARNING; marque="[PERTURBÉ] " ;;
        *) niveau=$OK; marque="" ;;
    esac
    (( niveau > OK )) && (( nb_graves++ ))
    (( niveau > etat )) && etat=$niveau
    cible="ligne(s) ${routes}"
    [[ -z "$routes" ]] && cible="arrêt(s) ${stops:-tous}"
    details+=("${marque}${cible} : ${titre}")
done <<< "$(grep -v '^HORODATAGE' <<< "$resultat")"

perfdata="'alertes'=${nb_alertes};;;0 'alertes_graves'=${nb_graves};;;0"
portee="tout le réseau"
[[ -n "$lignes" || -n "$arrets" ]] && portee="${lignes:+lignes ${lignes}}${lignes:+${arrets:+, }}${arrets:+arrêts ${arrets}}"

if (( nb_alertes == 0 )); then
    echo "OK - Aucune perturbation en cours (${portee}) | ${perfdata}"
    exit $OK
fi
case $etat in
    2) libelle="CRITICAL" ;;
    1) libelle="WARNING" ;;
    *) libelle="OK" ;;
esac
sortie=$(printf '%s / ' "${details[@]}")
echo "${libelle} - ${nb_alertes} perturbation(s) en cours (${portee}) : ${sortie% / } | ${perfdata}"
exit "$etat"
