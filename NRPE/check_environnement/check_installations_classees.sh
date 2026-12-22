#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_installations_classees.sh
# Description : Les N installations classées pour la protection de
#               l'environnement (ICPE : usines, élevages, entrepôts,
#               carrières…) les plus proches d'un point, d'après l'API
#               Géorisques (BRGM / ministère de la Transition écologique,
#               sans clé) : distance, régime, statut Seveso. Sonde
#               d'information : OK, sauf site Seveso seuil haut à moins de
#               -w km (WARNING) ou -c km (CRITICAL). Les établissements
#               « Non ICPE » sont écartés.
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_installations_classees.sh -l <lat,lon> [-n <nombre>] [-R <km>] [-w <km>] [-c <km>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Les 10 plus proches du domicile :
#   ./check_installations_classees.sh -l 47.8725,-3.5547
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_installations_classees.sh -l "$_SERVICEPOSITION$" -n "$_SERVICENOMBRE$" -R "$_SERVICERAYON$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
#   (macros du service, un champ vide = valeur par défaut)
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
readonly API="https://georisques.gouv.fr/api/v1/installations_classees"
export LC_ALL=C

# Temps accordé au prochain appel : -t au plus, 50 s pour l'ensemble (Centreon coupe à 60 s)
reste() {
    local r=$(( 50 - SECONDS ))
    (( r > timeout )) && r=$timeout
    (( r < 1 )) && r=1
    echo "$r"
}

afficher_aide() {
    echo "Usage : $(basename "$0") -l <lat,lon> [-n <nombre>] [-R <km>] [-w <km>] [-c <km>] [-t <timeout>]"
    echo ""
    echo "  -l  Position, latitude,longitude (obligatoire)"
    echo "  -n  Nombre d'installations listées (défaut: 10)"
    echo "  -R  Rayon de recherche en km, 10 au plus (défaut: 10)"
    echo "  -w  Distance WARNING d'un site Seveso seuil haut, en km (défaut: 5)"
    echo "  -c  Distance CRITICAL d'un site Seveso seuil haut, en km (défaut: 2)"
    echo "  -t  Timeout des appels HTTP en secondes (défaut: 40)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

position=""
nombre=10
rayon=10
seuil_warning=5
seuil_critical=2
timeout=40

while getopts "l:n:R:w:c:t:h" opt; do
    case $opt in
        l) position="$OPTARG" ;;
        n) nombre="${OPTARG:-$nombre}" ;;
        R) rayon="${OPTARG:-$rayon}" ;;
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
metres=$(awk -v r="$rayon" 'BEGIN { r = (r > 10) ? 10 : r; printf "%d", r * 1000 }')

# L'API pagine par 100 au plus : chaque page est ajoutée au fichier (une
# par ligne), assemblée en une seule passe jq ; accumuler le JSON dans une
# variable passée en argument dépasse la taille maximale d'argv.
pages_json=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$pages_json"' EXIT
page=1
while :; do
    json=$(curl -s --max-time "$(reste)" "${API}?latlon=${longitude},${latitude}&rayon=${metres}&page_size=100&page=${page}" 2>/dev/null)
    jq -e '.data' <<< "$json" &>/dev/null || { echo "UNKNOWN - API Géorisques injoignable ou réponse illisible (page ${page})"; exit $UNKNOWN; }
    jq -c '.data' <<< "$json" >> "$pages_json"
    pages=$(jq -r '.total_pages // 1' <<< "$json")
    (( page >= pages || page >= 10 )) && break
    (( page++ ))
done

# Ligne : distance_km<US>nom<US>commune<US>régime<US>seveso
liste=$(jq -rs --argjson la "$latitude" --argjson lo "$longitude" --argjson n "$nombre" '
    add
    | def rad: . * 3.141592653589793 / 180;
    map(select(.regime != "Non ICPE" and .latitude != null)
        | . + {d: ((((.latitude - $la) | rad / 2 | sin) as $a | ((.longitude - $lo) | rad / 2 | sin) as $b
                    | ($a * $a + ($la | rad | cos) * (.latitude | rad | cos) * $b * $b)) | sqrt | asin * 12742)})
    | sort_by(.d)
    | (.[0:$n][] | [(.d * 100 | round / 100), .raisonSociale, .commune, .regime, (.statutSeveso // "")] | map(tostring) | join("\u001f")),
      ("SEVESO\u001f" + ([.[] | select(.statutSeveso == "Seveso seuil haut") | .d] | min // "" | tostring)),
      ("TOTAL\u001f" + (length | tostring) + "\u001f" + ([.[] | select(.statutSeveso | tostring | test("Seveso seuil"))] | length | tostring))
' "$pages_json" 2>/dev/null)
[[ -z "$liste" ]] && { echo "UNKNOWN - Calcul des distances impossible"; exit $UNKNOWN; }

seveso_haut=$(grep '^SEVESO' <<< "$liste" | cut -d$'\x1f' -f2)
IFS=$'\x1f' read -r _ total nb_seveso <<< "$(grep '^TOTAL' <<< "$liste")"

details=()
plus_proche=""
while IFS=$'\x1f' read -r distance nom commune regime seveso; do
    [[ -z "$nom" || "$distance" == "SEVESO" || "$distance" == "TOTAL" ]] && continue
    [[ -z "$plus_proche" ]] && plus_proche=$distance
    marque=""
    [[ "$seveso" == Seveso\ seuil* ]] && marque=" [${seveso^^}]"
    details+=("$(printf '%.1f' "$distance") km ${nom} (${commune}, ${regime,,})${marque}")
done <<< "$liste"

etat=$OK
if [[ -n "$seveso_haut" ]]; then
    awk -v d="$seveso_haut" -v s="$seuil_warning" 'BEGIN { exit !(d <= s) }' && etat=$WARNING
    awk -v d="$seveso_haut" -v s="$seuil_critical" 'BEGIN { exit !(d <= s) }' && etat=$CRITICAL
fi
case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
sortie=$(printf '%s / ' "${details[@]}")
echo "${l} - ${total} installation(s) classée(s) à moins de ${rayon} km dont ${nb_seveso} Seveso — les ${#details[@]} plus proches : ${sortie% / } | 'installations'=${total};;;0 'seveso'=${nb_seveso};;;0 'plus_proche'=${plus_proche:-0}km;;;0"
exit "$etat"
