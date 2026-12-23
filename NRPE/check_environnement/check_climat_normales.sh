#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_climat_normales.sh
# Description : Pluie et température des 30 et 90 derniers jours mesurées à
#               une station Météo-France, comparées à la normale 1991-2020 de
#               la même station sur la même période de l'année (API Données
#               climatologiques, clé dans /etc/centreon/meteofrance_credentials.conf).
#               La normale est la moyenne des cumuls et températures
#               mensuels de 1991 à 2020, ramenée au jour. Alerte sur le
#               déficit de pluie des 90 jours (sécheresse météorologique),
#               en % de la normale.
#               L'API limite une commande à un an : les 30 années de normale
#               se constituent au fil des premiers contrôles (15 ans par
#               passage), puis restent en cache.
#               Cache : /var/tmp/centreon_climat_<station>_* (normales
#               permanentes, mesures récentes 6 h).
# Date        : 2026-12-23
# Version     : 1.3
# Usage       : ./check_climat_normales.sh [-s <station>] [-w <%>] [-c <%>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Lorient-Lann Bihoué, alerte sous 60 % de la pluie normale sur 90 jours :
#   ./check_climat_normales.sh
#
#   Alerte plus précoce :
#   ./check_climat_normales.sh -w 75 -c 50
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_climat_normales.sh -s "$_SERVICESTATION$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly API="https://public-api.meteofrance.fr/public/DPClim/v1"
readonly CREDENTIALS="/etc/centreon/meteofrance_credentials.conf"
readonly ANNEE_DEBUT=1991
readonly ANNEE_FIN=2020
readonly ANNEES_PAR_PASSAGE=15
readonly DUREE_CACHE=21600
export LC_ALL=C

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

# Temps accordé au prochain appel : -t au plus, 50 s pour l'ensemble (Centreon coupe à 60 s)
reste() {
    local r=$(( 50 - SECONDS ))
    (( r > timeout )) && r=$timeout
    (( r < 1 )) && r=1
    echo "$r"
}

afficher_aide() {
    echo "Usage : $(basename "$0") [-s <station>] [-w <%>] [-c <%>] [-t <timeout>]"
    echo ""
    echo "  -s  Station Météo-France (défaut: 56185001, Lorient-Lann Bihoué)"
    echo "  -w  WARNING sous ce % de la pluie normale sur 90 jours (défaut: 60)"
    echo "  -c  CRITICAL sous ce % (défaut: 40)"
    echo "  -t  Timeout de chaque appel HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Commande asynchrone DPClim : $1 fréquence, $2 début, $3 fin (ISO) → CSV sur la sortie
commande() {
    local id code reponse i
    id=$(curl -s --max-time "$(reste)" --config <(option_curl header "apikey: ${cle}") "${API}/commande-station/$1?id-station=${station}&date-deb-periode=$2&date-fin-periode=$3" 2>/dev/null \
        | jq -r '.elaboreProduitAvecDemandeResponse.return // empty' 2>/dev/null)
    [[ -n "$id" ]] || return 1
    for i in 1 2 3 4 5; do
        (( SECONDS < 45 )) || return 1
        reponse=$(curl -s --max-time "$(reste)" -w '\n%{http_code}' --config <(option_curl header "apikey: ${cle}") "${API}/commande/fichier?id-cmde=${id}" 2>/dev/null)
        code=${reponse##*$'\n'}
        [[ "$code" == 20[01] ]] && break
        sleep 3
    done
    [[ "${reponse%$'\n'*}" == POSTE\;* ]] || return 1
    printf '%s\n' "${reponse%$'\n'*}"
}

# Extrait les colonnes DATE;RR;TM d'un CSV DPClim (virgule décimale → point)
extraire() {
    awk -F';' 'NR == 1 { for (i = 1; i <= NF; i++) c[$i] = i; next }
        { rr = $c["RR"]; tm = (c["TM"] && $c["TM"] != "") ? $c["TM"] : (c["TNTXM"] ? $c["TNTXM"] : "")
          gsub(",", ".", rr); gsub(",", ".", tm); print $c["DATE"] ";" rr ";" tm }'
}

station=56185001
seuil_warning=60
seuil_critical=40
timeout=20

while getopts "s:w:c:t:h" opt; do
    case $opt in
        s) station="${OPTARG:-$station}" ;;
        w) seuil_warning="${OPTARG:-$seuil_warning}" ;;
        c) seuil_critical="${OPTARG:-$seuil_critical}" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$station" =~ ^[0-9]{8}$ ]] || { echo "UNKNOWN - Identifiant de station invalide : ${station}"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }
[[ -r "$CREDENTIALS" ]] || { echo "UNKNOWN - ${CREDENTIALS} illisible"; exit $UNKNOWN; }
cle=$(sed -n 's/^MF_CLE=//p' "$CREDENTIALS")
[[ -n "$cle" ]] || { echo "UNKNOWN - MF_CLE absente de ${CREDENTIALS}"; exit $UNKNOWN; }

base="/var/tmp/centreon_climat_${station}"
if [[ ! -s "${base}_nom" ]]; then
    curl -s --max-time "$(reste)" --config <(option_curl header "apikey: ${cle}") "${API}/information-station?id-station=${station}" 2>/dev/null \
        | jq -r '.[0].nom // empty' 2>/dev/null > "${base}_nom"
fi
nom=$(LC_ALL=C.UTF-8 sed 's/.*/\L&/; s/\b\(.\)/\u\1/g' "${base}_nom" 2>/dev/null)
[[ -z "$nom" ]] && nom="station ${station}"

# Normales : une année par commande, au plus ANNEES_PAR_PASSAGE nouvelles par passage
touch "${base}_mensuel.csv"
faites=0
for (( annee = ANNEE_DEBUT; annee <= ANNEE_FIN && faites < ANNEES_PAR_PASSAGE && SECONDS < 30; annee++ )); do
    /usr/bin/grep -q "^${annee}" "${base}_mensuel.csv" && continue
    csv=$(commande mensuelle "${annee}-01-01T00:00:00Z" "${annee}-12-31T00:00:00Z") || break
    extraire <<< "$csv" | /usr/bin/grep -E "^${annee}[0-9]{2};" >> "${base}_mensuel.csv"
    (( faites++ ))
done
annees=$(cut -c1-4 "${base}_mensuel.csv" | sort -u | wc -l)
(( annees == 0 )) && { echo "UNKNOWN - Aucune donnée mensuelle obtenue pour la station ${station}"; exit $UNKNOWN; }

# Mesures quotidiennes des 92 derniers jours
if [[ ! -s "${base}_quotidien.csv" || $(( $(date +%s) - $(stat -c %Y "${base}_quotidien.csv") )) -gt $DUREE_CACHE ]]; then
    csv=$(commande quotidienne "$(date -u -d '-92 days' +%Y-%m-%dT00:00:00Z)" "$(date -u +%Y-%m-%dT00:00:00Z)") \
        && extraire <<< "$csv" > "${base}_quotidien.csv.$$" && mv -f "${base}_quotidien.csv.$$" "${base}_quotidien.csv"
fi
[[ -s "${base}_quotidien.csv" ]] || { echo "UNKNOWN - Mesures quotidiennes indisponibles pour la station ${station}"; exit $UNKNOWN; }

# pluie 30 j<US>normale 30 j<US>pluie 90 j<US>normale 90 j<US>T 30 j<US>normale T 30 j<US>jours 90 j
IFS=$'\x1f' read -r p30 n30 p90 n90 t30 nt30 j90 <<< "$(awk -F';' -v hier="$(date -d yesterday +%Y%m%d)" -v d30="$(date -d '-30 days' +%Y%m%d)" -v d90="$(date -d '-90 days' +%Y%m%d)" '
    function jours_mois(a, m) { return (m == 2) ? ((a % 4 == 0 && (a % 100 != 0 || a % 400 == 0)) ? 29 : 28) : (m == 4 || m == 6 || m == 9 || m == 11) ? 30 : 31 }
    FNR == NR { m = substr($1, 5, 2) + 0
                if ($2 != "") { SR[m] += $2; NR_[m]++ }
                if ($3 != "") { ST[m] += $3; NT[m]++ }
                next }
    $1 >= d90 && $1 <= hier && $2 != "" {
        m = substr($1, 5, 2) + 0; a = substr($1, 1, 4) + 0
        if (!NR_[m]) next
        nr = SR[m] / NR_[m] / jours_mois(a, m)
        p90 += $2; n90 += nr; j90++
        if ($1 > d30) { p30 += $2; n30 += nr; if ($3 != "" && NT[m]) { t30 += $3; nt30 += ST[m] / NT[m]; jt++ } }
    }
    END { printf "%.0f\037%.0f\037%.0f\037%.0f\037%s\037%s\037%d", p30, n30, p90, n90,
          jt ? sprintf("%.1f", t30 / jt) : "", jt ? sprintf("%.1f", nt30 / jt) : "", j90 }' "${base}_mensuel.csv" "${base}_quotidien.csv")"
(( j90 >= 60 )) || { echo "UNKNOWN - Trop peu de jours mesurés sur 90 jours (${j90})"; exit $UNKNOWN; }

pct() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.0f", (b > 0) ? 100 * a / b : 100 }'; }
pct30=$(pct "$p30" "$n30")
pct90=$(pct "$p90" "$n90")
etat=$OK
if (( annees == ANNEE_FIN - ANNEE_DEBUT + 1 )); then
    (( pct90 < seuil_critical )) && etat=$CRITICAL || { (( pct90 < seuil_warning )) && etat=$WARNING; }
fi
qualifier() { awk -v p="$1" 'BEGIN { print (p < 50) ? "très sec" : (p < 80) ? "sec" : (p <= 120) ? "normal" : (p <= 200) ? "humide" : "très humide" }'; }
texte="pluie 30 jours ${p30} mm, ${pct30} % de la normale ($(qualifier "$pct30")) / 90 jours ${p90} mm, ${pct90} % ($(qualifier "$pct90"))"
if [[ -n "$t30" ]]; then
    ecart=$(awk -v t="$t30" -v n="$nt30" 'BEGIN { printf "%+.1f", t - n }')
    texte+=" / température moyenne 30 jours ${t30} °C, ${ecart} °C par rapport à la normale"
fi
(( annees < ANNEE_FIN - ANNEE_DEBUT + 1 )) && texte+=" (normale en constitution : ${annees}/$(( ANNEE_FIN - ANNEE_DEBUT + 1 )) ans, alerte suspendue)"
case $etat in
    2) l="CRITICAL"; verdict="Sécheresse marquée" ;;
    1) l="WARNING"; verdict="Déficit de pluie" ;;
    *) l="OK"; verdict="Climat" ;;
esac
perf="'pluie_30j'=${p30}mm;;;0; 'pluie_90j'=${p90}mm;;;0; 'pluie_90j_normale'=${pct90}%;${seuil_warning}:;${seuil_critical}:;0;"
[[ -n "$t30" ]] && perf+=" 'ecart_temperature_30j'=${ecart}C;;;;"
echo "${l} - ${verdict} à ${nom} (normale 1991-2020) : ${texte} | ${perf}"
exit "$etat"
