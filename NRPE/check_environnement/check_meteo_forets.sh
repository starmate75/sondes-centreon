#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_meteo_forets.sh
# Description : Niveau officiel de danger de feux de forêt « Météo des
#               forêts » de Météo-France pour un département, demain (J+1)
#               et après-demain (J+2) (API Données publiques Météo des
#               forêts, clé dans /etc/centreon/meteofrance_credentials.conf).
#               Niveaux : 1 faible, 2 modéré, 3 élevé, 4 très élevé,
#               5 exceptionnel. Bulletin quotidien en saison seulement :
#               un bulletin de plus de 36 h est signalé et laisse OK.
#               Complète check_risque_incendie.sh (indice calculé au point).
#               Cache : /var/tmp/centreon_meteo_forets.csv (1 h).
# Date        : 2026-12-23
# Version     : 1.3
# Usage       : ./check_meteo_forets.sh [-d <département>] [-w <niveau>] [-c <niveau>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Finistère, alerte au niveau élevé, critique au niveau très élevé :
#   ./check_meteo_forets.sh
#
#   Var, alerte dès le niveau modéré :
#   ./check_meteo_forets.sh -d 83 -w 2 -c 3
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_meteo_forets.sh -d "$_SERVICEDEPARTEMENT$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly API="https://public-api.meteofrance.fr/public/DPMeteoForets/v1"
readonly CREDENTIALS="/etc/centreon/meteofrance_credentials.conf"
readonly CACHE="/var/tmp/centreon_meteo_forets.csv"
readonly DUREE_CACHE=3600
export LC_ALL=C

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    echo "Usage : $(basename "$0") [-d <département>] [-w <niveau>] [-c <niveau>] [-t <timeout>]"
    echo ""
    echo "  -d  Numéro du département (défaut: 29)"
    echo "  -w  Niveau WARNING, 1 à 5 (défaut: 3, élevé)"
    echo "  -c  Niveau CRITICAL, 1 à 5 (défaut: 4, très élevé)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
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

[[ "$departement" =~ ^[0-9]{2,3}$|^2[AB]$ ]] || { echo "UNKNOWN - Département invalide : ${departement}"; exit $UNKNOWN; }
[[ "$seuil_warning" =~ ^[1-5]$ && "$seuil_critical" =~ ^[1-5]$ ]] || { echo "UNKNOWN - Niveaux de seuil invalides (1 à 5)"; exit $UNKNOWN; }
[[ -r "$CREDENTIALS" ]] || { echo "UNKNOWN - ${CREDENTIALS} illisible"; exit $UNKNOWN; }
cle=$(sed -n 's/^MF_CLE=//p' "$CREDENTIALS")
[[ -n "$cle" ]] || { echo "UNKNOWN - MF_CLE absente de ${CREDENTIALS}"; exit $UNKNOWN; }

if [[ ! -s "$CACHE" || $(( $(date +%s) - $(stat -c %Y "$CACHE") )) -gt $DUREE_CACHE ]]; then
    csv=$(curl -s --max-time "$timeout" -w '\n%{http_code}' --config <(option_curl header "apikey: ${cle}") "${API}/carte/encours" 2>/dev/null)
    code_http=${csv##*$'\n'}
    csv=${csv%$'\n'*}
    if [[ "$code_http" == 40[13] ]]; then
        echo "UNKNOWN - Clé Météo-France refusée par l'API Météo des forêts (HTTP ${code_http})"
        exit $UNKNOWN
    elif [[ "$csv" == reference_time\;* ]]; then
        printf '%s\n' "$csv" > "${CACHE}.$$" && mv -f "${CACHE}.$$" "$CACHE"
    elif [[ ! -s "$CACHE" ]]; then
        echo "UNKNOWN - API Météo des forêts injoignable ou réponse inattendue"
        exit $UNKNOWN
    fi
fi
# Aucun bulletin d'octobre à mai : un cache ancien n'est anormal qu'en saison
if (( $(date +%s) - $(stat -c %Y "$CACHE") > 86400 )) && [[ "$(date +%m)" == 0[6-9] ]]; then
    echo "UNKNOWN - API Météo des forêts muette depuis le $(date -d "@$(stat -c %Y "$CACHE")" '+%d/%m %Hh%M')"
    exit $UNKNOWN
fi

# reference_time;dep_code;niveau_j1;niveau_j2;dep_nom
IFS=';' read -r reference _ j1 j2 nom <<< "$(awk -F';' -v d="$departement" '$2 == d { print; exit }' "$CACHE")"
[[ "$j1" =~ ^[0-9]+$ && "$j2" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Département ${departement} absent du bulletin Météo des forêts"; exit $UNKNOWN; }

declare -A NIVEAU=([1]="faible" [2]="modéré" [3]="élevé" [4]="très élevé" [5]="exceptionnel")
publication=$(TZ=UTC date -d "$reference" +%s 2>/dev/null || echo 0)
age=$(( $(date +%s) - publication ))
jour_j1=$(TZ=Europe/Paris date -d "@$(( publication + 86400 ))" +%d/%m)
jour_j2=$(TZ=Europe/Paris date -d "@$(( publication + 172800 ))" +%d/%m)
max=$(( j1 > j2 ? j1 : j2 ))

etat=$OK
if (( age > 129600 )); then
    texte="pas de bulletin depuis le $(TZ=Europe/Paris date -d "@${publication}" +%d/%m) (hors saison), dernier : ${NIVEAU[$j1]:-niveau $j1} le ${jour_j1}, ${NIVEAU[$j2]:-niveau $j2} le ${jour_j2}"
else
    (( max >= seuil_critical )) && etat=$CRITICAL || { (( max >= seuil_warning )) && etat=$WARNING; }
    texte="danger ${NIVEAU[$j1]:-niveau $j1} demain ${jour_j1}, ${NIVEAU[$j2]:-niveau $j2} le ${jour_j2}"
fi
case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
echo "${l} - Météo des forêts ${nom} : ${texte} | 'niveau_j1'=${j1};${seuil_warning};${seuil_critical};1;5 'niveau_j2'=${j2};${seuil_warning};${seuil_critical};1;5"
exit "$etat"
