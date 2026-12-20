#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_trains_trajet.sh
# Description : Retards et suppressions des trains SNCF directs d'une gare A
#               vers une gare B, d'après le flux temps réel national SIRI
#               Lite EstimatedTimetable (transport.data.gouv.fr, sans clé).
#               Le flux couvre les trains en circulation et ceux partant
#               dans les ~4 h ; un train arrivé en sort, l'état du service
#               suit donc les trains en cours et à venir. Le retard retenu
#               est celui à l'arrivée en B ; un train supprimé, en totalité
#               ou à l'une des deux gares, est CRITICAL. -p restreint aux
#               départs d'une plage horaire. 15 Mo par appel, ni compressés
#               ni en cache.
#               Code UIC d'une gare française : -l <nom> le recherche dans
#               la liste des gares de voyageurs de SNCF Open Data (sans
#               clé), ou bien https://ressources.data.sncf.com/explore/dataset/gares-de-voyageurs/
#               (colonne codes_uic). Une grande gare a plusieurs codes
#               (surface, souterrain…) : les passer tous, séparés par des
#               virgules, le flux citant tantôt l'un, tantôt l'autre.
# Date        : 2026-10-11
# Version     : 1.5
# MODIF       : 2026-12-19 - 1.5 : recherche du code UIC d'une gare (-l), plusieurs codes par gare acceptés
# Usage       : ./check_trains_trajet.sh -o <UIC_départ> -a <UIC_arrivée> [-p <HH:MM-HH:MM>] [-w <min>] [-c <min>] [-t <timeout>]
#               ./check_trains_trajet.sh -l <nom de gare>
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Quimperlé → Paris-Montparnasse :
#   ./check_trains_trajet.sh -o 87476317 -a 87391003
#
#   Paris-Montparnasse → Quimperlé, départs de 16 h à 20 h seulement :
#   ./check_trains_trajet.sh -o 87391003 -a 87476317 -p 16:00-20:00
#
#   Rechercher le code UIC d'une gare (ici Lyon) :
#   ./check_trains_trajet.sh -l lyon
#
#   Gare à plusieurs codes, Paris-Gare-de-Lyon → Lyon Part Dieu :
#   ./check_trains_trajet.sh -o 87686030,87686006 -a 87723197
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_trains_trajet.sh -o "$_SERVICEGAREDEPART$" -a "$_SERVICEGAREARRIVEE$" -p "$_SERVICEPLAGE$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly FLUX="https://proxy.transport.data.gouv.fr/resource/sncf-siri-lite-estimated-timetable"
readonly AGE_FLUX_MAX=1800
readonly GARES="https://ressources.data.sncf.com/api/explore/v2.1/catalog/datasets/gares-de-voyageurs/records"

afficher_aide() {
    echo "Usage : $(basename "$0") -o <UIC_départ> -a <UIC_arrivée> [-p <HH:MM-HH:MM>] [-w <min>] [-c <min>] [-t <timeout>]"
    echo "        $(basename "$0") -l <nom de gare>"
    echo ""
    echo "  -o  Code UIC à 8 chiffres de la gare de départ, ex. 87476317 Quimperlé (obligatoire)"
    echo "  -a  Code UIC à 8 chiffres de la gare d'arrivée, ex. 87391003 Paris-Montparnasse (obligatoire)"
    echo "      Une gare à plusieurs codes : les donner tous, séparés par des virgules"
    echo "  -l  Recherche le code UIC d'une gare française par son nom"
    echo "      (ou https://ressources.data.sncf.com/explore/dataset/gares-de-voyageurs/, colonne codes_uic)"
    echo "  -p  Plage des heures de départ, heure locale (défaut: toute la journée)"
    echo "  -w  Retard à l'arrivée WARNING en minutes (défaut: 15)"
    echo "  -c  Retard à l'arrivée CRITICAL en minutes (défaut: 60)"
    echo "  -t  Timeout du téléchargement en secondes (défaut: 45, sous le service_check_timeout du moteur)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

depart=""
arrivee=""
plage="00:00-23:59"
seuil_warning=15
seuil_critical=60
timeout=45
recherche=""

while getopts "o:a:l:p:w:c:t:h" opt; do
    case $opt in
        o) depart="${OPTARG//;/,}" ;;
        a) arrivee="${OPTARG//;/,}" ;;
        l) recherche="$OPTARG" ;;
        p) plage="${OPTARG:-$plage}" ;;
        w) seuil_warning="${OPTARG:-$seuil_warning}" ;;
        c) seuil_critical="${OPTARG:-$seuil_critical}" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

# Recherche de code UIC : sortie pour un humain, pas pour Centreon
if [[ -n "$recherche" ]]; then
    command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise pour -l"; exit $UNKNOWN; }
    filtre="search(nom,\"${recherche//\"/}\")"
    resultats=$(curl -s --max-time 20 -G "$GARES" --data-urlencode "where=${filtre}" \
        --data-urlencode "select=nom,codes_uic" --data-urlencode "order_by=nom" --data-urlencode "limit=30" 2>/dev/null)
    jq -e '.results | type == "array"' <<< "$resultats" &>/dev/null || { echo "SNCF Open Data indisponible"; exit $UNKNOWN; }
    (( $(jq '.results | length' <<< "$resultats") > 0 )) || { echo "Aucune gare de voyageurs trouvée pour « ${recherche} »"; exit $UNKNOWN; }
    jq -r '.results[] | [(.codes_uic | gsub(";"; ",")), .nom] | @tsv' <<< "$resultats" \
        | awk -F'\t' '{ c[NR] = $1; n[NR] = $2; if (length($1) > l) l = length($1) }
            END { if (l < 16) l = 16; f = "%-" l + 2 "s%s\n"; printf f, "CODE UIC (-o/-a)", "GARE"
                  for (i = 1; i <= NR; i++) printf f, c[i], n[i] }'
    exit $OK
fi

[[ "$depart" =~ ^[0-9]{8}(,[0-9]{8})*$ ]] || { echo "UNKNOWN - Code UIC de départ manquant ou invalide (-o, 8 chiffres)"; exit $UNKNOWN; }
[[ "$arrivee" =~ ^[0-9]{8}(,[0-9]{8})*$ ]] || { echo "UNKNOWN - Code UIC d'arrivée manquant ou invalide (-a, 8 chiffres)"; exit $UNKNOWN; }
[[ "$plage" =~ ^([0-2][0-9]:[0-5][0-9])-([0-2][0-9]:[0-5][0-9])$ ]] || { echo "UNKNOWN - Plage horaire manquante ou invalide (-p HH:MM-HH:MM)"; exit $UNKNOWN; }
plage_debut=${BASH_REMATCH[1]}
plage_fin=${BASH_REMATCH[2]}
command -v gawk &>/dev/null || { echo "UNKNOWN - gawk est requis (mktime en UTC)"; exit $UNKNOWN; }

fichier=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$fichier"' EXIT

code_http=$(curl -s --max-time "$timeout" -o "$fichier" -w '%{http_code}' "$FLUX" 2>/dev/null)
code=$?
[[ $code -ne 0 ]] && { echo "UNKNOWN - Flux SNCF injoignable (curl exit ${code})"; exit $UNKNOWN; }
[[ "$code_http" != "200" ]] && { echo "UNKNOWN - Flux SNCF : réponse HTTP ${code_http}"; exit $UNKNOWN; }

# Le flux XML tient sur une ligne : chaque balise devient un enregistrement
# (RS="<"). Sortie : "FLUX<US>horodatage", puis une ligne par train retenu :
# départ_prévu_HH:MM<US>numéro<US>retard_départ_s<US>retard_arrivée_s<US>supprimé<US>arrivée_prévue_HH:MM
resultat=$(LC_ALL=C.UTF-8 gawk -v RS='<' -v codes_o="$depart" \
    -v codes_a="$arrivee" -v debut="$plage_debut" -v fin="$plage_fin" '
    BEGIN {
        n = split(codes_o, t, ","); for (i = 1; i <= n; i++) gare_o["FR:ScheduledStopPoint::" t[i]] = 1
        n = split(codes_a, t, ","); for (i = 1; i <= n; i++) gare_a["FR:ScheduledStopPoint::" t[i]] = 1
    }
    function epoch(iso,    d, t, z) {
        if (!match(iso, /^([0-9]+)-([0-9]+)-([0-9]+)T([0-9]+):([0-9]+):([0-9]+)/, d)) return 0
        t = mktime(d[1] " " d[2] " " d[3] " " d[4] " " d[5] " " d[6], 1)
        if (match(iso, /([+-])([0-9]{2}):([0-9]{2})$/, z))
            t -= (z[1] == "-" ? -1 : 1) * (z[2] * 3600 + z[3] * 60)
        return t
    }
    function ecart(prevue, attendue) { return (prevue != "" && attendue != "") ? epoch(attendue) - epoch(prevue) : 0 }
    {
        n = index($0, ">"); balise = substr($0, 1, n - 1); texte = substr($0, n + 1)
        sub(/ .*/, "", balise)
        gsub(/&apos;/, "\047", texte); gsub(/&amp;/, "\\&", texte)
    }
    balise == "ResponseTimestamp" && !horodatage { horodatage = texte; print "FLUX\037" epoch(texte) }
    balise == "EstimatedVehicleJourney" {
        train = ""; supp_trajet = 0; dans_passage = 0
        ordre_o = ordre_a = ""; supp_o = supp_a = 0
        o_dep = o_dep_att = a_arr = a_arr_att = ""
    }
    balise == "TrainNumberRef" { train = texte }
    balise == "RecordedCall" || balise == "EstimatedCall" {
        dans_passage = 1; arret = ""; ordre = ""; supp = 0
        aimed_arr = aimed_dep = exp_arr = exp_dep = ""
    }
    balise == "Cancellation" && texte == "true" { if (dans_passage) supp = 1; else supp_trajet = 1 }
    balise == "StopPointRef" { arret = texte }
    balise == "StopPointName" { if (arret in gare_o) nom_o = texte; if (arret in gare_a) nom_a = texte }
    balise == "Order" { ordre = texte + 0 }
    balise == "AimedArrivalTime" { aimed_arr = texte }
    balise == "AimedDepartureTime" { aimed_dep = texte }
    balise == "ExpectedArrivalTime" { exp_arr = texte }
    balise == "ExpectedDepartureTime" { exp_dep = texte }
    balise == "/RecordedCall" || balise == "/EstimatedCall" {
        if (arret in gare_o) { ordre_o = ordre; supp_o = supp; o_dep = aimed_dep; o_dep_att = exp_dep }
        if (arret in gare_a) { ordre_a = ordre; supp_a = supp; a_arr = aimed_arr; a_arr_att = exp_arr }
        dans_passage = 0
    }
    balise == "/EstimatedVehicleJourney" {
        if (ordre_o == "" || ordre_a == "" || ordre_o >= ordre_a || o_dep == "") next
        heure = substr(o_dep, 12, 5)
        if (heure < debut || heure > fin) next
        printf "%s\037%s\037%d\037%d\037%d\037%s\n", heure, train,
            ecart(o_dep, o_dep_att), ecart(a_arr, a_arr_att), (supp_trajet || supp_o || supp_a), substr(a_arr, 12, 5)
    }
    END { print "NOMS\037" nom_o "\037" nom_a }
' "$fichier" 2>/dev/null)

entete=$(grep -m1 '^FLUX' <<< "$resultat")
[[ -z "$entete" ]] && { echo "UNKNOWN - Flux SNCF illisible (pas de ResponseTimestamp)"; exit $UNKNOWN; }
age_flux=$(( $(date +%s) - $(cut -d$'\x1f' -f2 <<< "$entete") ))
(( age_flux > AGE_FLUX_MAX )) && { echo "UNKNOWN - Flux SNCF figé depuis $(( age_flux / 60 )) min"; exit $UNKNOWN; }

# Un même train peut figurer deux fois (mise à jour en cours de publication)
IFS=$'\x1f' read -r _ nom_depart nom_arrivee <<< "$(grep -m1 '^NOMS' <<< "$resultat")"
trains=$(grep -v '^FLUX\|^NOMS' <<< "$resultat" | sort -t$'\x1f' -k1,1 -k2,2 -u)

etat=$OK
nb_trains=0
nb_supprimes=0
nb_retards=0
retard_max=0
details=()
while IFS=$'\x1f' read -r heure train retard_dep retard_arr supprime heure_arr; do
    [[ -z "$train" ]] && continue
    (( nb_trains++ ))
    libelle="${heure/:/h} n°${train}"
    if (( supprime )); then
        (( nb_supprimes++ ))
        details+=("${libelle} SUPPRIMÉ")
        etat=$CRITICAL
        continue
    fi
    minutes=$(( retard_arr / 60 ))
    (( minutes < 0 )) && minutes=0
    (( minutes > retard_max )) && retard_max=$minutes
    if (( minutes >= seuil_warning )); then
        (( nb_retards++ ))
        details+=("${libelle} arrivée ${heure_arr/:/h} +${minutes} min")
        if (( minutes >= seuil_critical )); then etat=$CRITICAL; elif (( etat < WARNING )); then etat=$WARNING; fi
    else
        details+=("${libelle} arrivée ${heure_arr/:/h}$( (( minutes > 0 )) && echo " +${minutes} min" || echo " à l'heure")")
    fi
done <<< "$trains"

perfdata="'trains'=${nb_trains};;;0 'supprimes'=${nb_supprimes};;;0 'retardes'=${nb_retards};;;0 'retard_max'=${retard_max}min;${seuil_warning};${seuil_critical};0"
trajet="${nom_depart:-$depart} → ${nom_arrivee:-$arrivee}"
[[ "$plage" != "00:00-23:59" ]] && trajet+=", départs ${plage_debut}-${plage_fin}"

if (( nb_trains == 0 )); then
    echo "OK - Aucun train ${trajet} en circulation ni au départ dans les ~4 h | ${perfdata}"
    exit $OK
fi

case $etat in
    2) libelle_etat="CRITICAL" ;;
    1) libelle_etat="WARNING" ;;
    *) libelle_etat="OK" ;;
esac
sortie=$(printf '%s / ' "${details[@]}")
echo "${libelle_etat} - ${sortie% / } (${trajet}) | ${perfdata}"
exit "$etat"
