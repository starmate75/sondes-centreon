#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vigilance_meteo.sh
# Description : Vigilance météorologique officielle de Météo-France pour un
#               département (API Données publiques Vigilance, clé dans
#               /etc/centreon/meteofrance_credentials.conf), aujourd'hui et
#               demain, phénomène par phénomène : vent violent,
#               pluie-inondation, orages, crues, neige-verglas, canicule,
#               grand froid, avalanches, et vagues-submersion sur le
#               littoral du département (domaine <dép>10). Chaque phénomène
#               en jaune ou plus est daté (créneau de la couleur maximale).
#               Le bulletin de suivi, quand il existe, part dans la sortie
#               longue. Couleurs : 1 vert, 2 jaune, 3 orange, 4 rouge.
#               Cache : /var/tmp/centreon_vigilance_meteo.json (10 min).
# Date        : 2026-12-23
# Version     : 1.3
# Usage       : ./check_vigilance_meteo.sh [-d <département>] [-w <couleur>] [-c <couleur>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Finistère, alerte en orange, critique en rouge :
#   ./check_vigilance_meteo.sh
#
#   Morbihan, alerte dès le jaune :
#   ./check_vigilance_meteo.sh -d 56 -w 2 -c 3
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_vigilance_meteo.sh -d "$_SERVICEDEPARTEMENT$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly API="https://public-api.meteofrance.fr/public/DPVigilance/v1"
readonly CREDENTIALS="/etc/centreon/meteofrance_credentials.conf"
readonly CACHE="/var/tmp/centreon_vigilance_meteo.json"
readonly DUREE_CACHE=600
export LC_ALL=C

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    echo "Usage : $(basename "$0") [-d <département>] [-w <couleur>] [-c <couleur>] [-t <timeout>]"
    echo ""
    echo "  -d  Numéro du département (défaut: 29)"
    echo "  -w  Couleur WARNING : 2 jaune, 3 orange, 4 rouge (défaut: 3)"
    echo "  -c  Couleur CRITICAL (défaut: 4)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Date ISO UTC → « jeu. 22h » (heure de Paris)
heure_locale() {
    local jours_fr=("" lun. mar. mer. jeu. ven. sam. dim.)
    echo "${jours_fr[$(TZ=Europe/Paris date -d "$1" +%u)]} $(TZ=Europe/Paris date -d "$1" +%H)h"
}

departement=29
seuil_warning=3
seuil_critical=4
timeout=20

while getopts "d:w:c:t:h" opt; do
    case $opt in
        d) departement="${OPTARG:-$departement}" ;;
        w) seuil_warning="${OPTARG:-$seuil_warning}" ;;
        c) seuil_critical="${OPTARG:-$seuil_critical}" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$departement" =~ ^[0-9]{2}$|^2[AB]$ ]] || { echo "UNKNOWN - Département invalide : ${departement}"; exit $UNKNOWN; }
[[ "$seuil_warning" =~ ^[1-4]$ && "$seuil_critical" =~ ^[1-4]$ ]] || { echo "UNKNOWN - Couleurs de seuil invalides (1 à 4)"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }
[[ -r "$CREDENTIALS" ]] || { echo "UNKNOWN - ${CREDENTIALS} illisible"; exit $UNKNOWN; }
cle=$(sed -n 's/^MF_CLE=//p' "$CREDENTIALS")
[[ -n "$cle" ]] || { echo "UNKNOWN - MF_CLE absente de ${CREDENTIALS}"; exit $UNKNOWN; }

if [[ ! -s "$CACHE" || $(( $(date +%s) - $(stat -c %Y "$CACHE") )) -gt $DUREE_CACHE ]]; then
    curl -s --max-time "$timeout" --config <(option_curl header "apikey: ${cle}") "${API}/cartevigilance/encours" -o "${CACHE}.carte.$$" 2>/dev/null
    curl -s --max-time "$timeout" --config <(option_curl header "apikey: ${cle}") "${API}/textesvigilance/encours" -o "${CACHE}.textes.$$" 2>/dev/null
    jq -e . "${CACHE}.textes.$$" &>/dev/null || echo null > "${CACHE}.textes.$$"
    if jq -e '.product.periods' "${CACHE}.carte.$$" &>/dev/null; then
        jq -n --slurpfile c "${CACHE}.carte.$$" --slurpfile t "${CACHE}.textes.$$" '{carte: $c[0], textes: $t[0]}' > "${CACHE}.$$" && mv -f "${CACHE}.$$" "$CACHE"
    fi
    rm -f "${CACHE}.carte.$$" "${CACHE}.textes.$$"
    [[ -s "$CACHE" ]] || { echo "UNKNOWN - API Vigilance injoignable ou réponse inattendue"; exit $UNKNOWN; }
fi
(( $(date +%s) - $(stat -c %Y "$CACHE") > 10800 )) && { echo "UNKNOWN - API Vigilance muette ou clé refusée depuis le $(date -d "@$(stat -c %Y "$CACHE")" '+%d/%m %Hh%M')"; exit $UNKNOWN; }

# Un phénomène par ligne : échéance<US>phénomène<US>couleur max<US>début<US>fin
lignes=$(TZ=UTC jq -r --arg d "$departement" '
    {"1":"vent violent","2":"pluie-inondation","3":"orages","4":"crues","5":"neige-verglas","6":"canicule","7":"grand froid","8":"avalanches","9":"vagues-submersion"} as $nom
    | .carte.product.periods[] | .echeance as $e
    | .timelaps.domain_ids[] | select(.domain_id == $d or .domain_id == ($d + "10"))
    | .phenomenon_items[] | select(.phenomenon_max_color_id >= 2)
    | .phenomenon_max_color_id as $m
    | [.timelaps_items[] | select(.color_id == $m)] as $t
    | [$e, ($nom[.phenomenon_id] // ("phénomène " + .phenomenon_id)), $m, ($t[0].begin_time // ""), ($t[-1].end_time // "")]
    | map(tostring) | join("\u001f")' "$CACHE")
maj=$(jq -r '.carte.product.update_time // empty' "$CACHE")
nb_domaines=$(jq --arg d "$departement" '[.carte.product.periods[0].timelaps.domain_ids[] | select(.domain_id == $d)] | length' "$CACHE")
(( nb_domaines > 0 )) || { echo "UNKNOWN - Département ${departement} absent de la carte de vigilance"; exit $UNKNOWN; }

declare -A COULEUR=([1]="vert" [2]="jaune" [3]="orange" [4]="rouge")
etat=$OK
max=1
details=()
# Les créneaux d'un même phénomène et d'une même couleur qui se suivent (J puis J1) sont fusionnés
declare -A debut_de=() fin_de=() couleur_de=() suite_de=()
ordre=()
while IFS=$'\x1f' read -r echeance phenomene couleur debut fin; do
    [[ -z "$echeance" ]] && continue
    (( couleur > max )) && max=$couleur
    if [[ -n "${couleur_de[$phenomene]:-}" ]]; then
        if (( couleur > couleur_de[$phenomene] )); then
            couleur_de[$phenomene]=$couleur; debut_de[$phenomene]=$debut; fin_de[$phenomene]=$fin; suite_de[$phenomene]=""
        elif (( couleur == couleur_de[$phenomene] )) && [[ "$debut" == "${fin_de[$phenomene]}" ]]; then
            fin_de[$phenomene]=$fin
        elif (( couleur == couleur_de[$phenomene] )) && [[ -n "$debut" ]]; then
            suite_de[$phenomene]+=", $(heure_locale "$debut") → $(heure_locale "$fin")"
        fi
        continue
    fi
    ordre+=("$phenomene")
    couleur_de[$phenomene]=$couleur; debut_de[$phenomene]=$debut; fin_de[$phenomene]=$fin
done <<< "$lignes"
for phenomene in "${ordre[@]}"; do
    couleur=${couleur_de[$phenomene]}
    texte="${COULEUR[$couleur]} ${phenomene}"
    (( couleur >= seuil_warning )) && texte="${texte^^}"
    [[ -n "${debut_de[$phenomene]}" ]] && texte+=" $(heure_locale "${debut_de[$phenomene]}") → $(heure_locale "${fin_de[$phenomene]}")${suite_de[$phenomene]:-}"
    details+=("$texte")
done

(( max >= seuil_critical )) && etat=$CRITICAL || { (( max >= seuil_warning )) && etat=$WARNING; }
case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
nom=$(jq -r --arg d "$departement" '[.textes.product.text_bloc_items[]? | select(.domain_id == $d) | .domain_name][0] // empty' "$CACHE")
[[ -z "$nom" ]] && nom="département ${departement}"
if (( ${#details[@]} == 0 )); then
    resume="Vigilance verte en ${nom} aujourd'hui et demain"
else
    resume="Vigilance ${COULEUR[$max]} en ${nom} : $(printf '%s / ' "${details[@]}")"
    resume=${resume% / }
fi
echo "${l} - ${resume} (carte de $(heure_locale "$maj")) | 'couleur_max'=${max};${seuil_warning};${seuil_critical};1;4"
# Bulletin de suivi (publié à l'échelle de la zone, donc seulement quand le département est en orange ou rouge)
(( max >= 3 )) && jq -r --arg d "$departement" '.textes.product.text_bloc_items[]? | select(.domain_id == $d) | .bloc_items[]?.text_items[]?.term_items[]?.subdivision_text[]?.text[]? // empty' "$CACHE" 2>/dev/null | tr -d '\r' | sed 's/|/\//g' | head -20
exit "$etat"
