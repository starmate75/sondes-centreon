#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_epidemies.sh
# Description : Épidémies saisonnières dans une région, d'après le réseau
#               Sentinelles (Inserm / Sorbonne Université, API publique sans
#               clé, mise à jour chaque mardi pour la semaine écoulée) :
#               infections respiratoires aiguës (IRA : grippe, Covid, VRS…),
#               diarrhées aiguës, varicelle ; incidence pour 100 000
#               habitants.
#               Sentinelles ne publie son seuil épidémique qu'au niveau
#               national : la sonde le reconstruit pour la région avec la
#               même méthode (régression périodique de Serfling sur les
#               -a dernières années, après retrait des 15 % de semaines les
#               plus hautes ; seuil = valeur attendue + 1.645 écart-type,
#               soit le 95e centile unilatéral). Épidémie = deux semaines
#               de suite au-dessus du seuil → WARNING. -c en fait un
#               CRITICAL au-delà d'un multiple du seuil.
#               Cache : /var/tmp/centreon_sentinelles_<indicateur>.json (6 h) ;
#               l'API limite à 15 requêtes par 10 minutes et par IP.
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_epidemies.sh [-R <code région>] [-I <indicateurs>] [-a <années>] [-c <multiple>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Bretagne, les trois indicateurs :
#   ./check_epidemies.sh
#
#   Pays de la Loire, IRA seulement, CRITICAL au double du seuil :
#   ./check_epidemies.sh -R 52 -I ira -c 2
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_epidemies.sh -R "$_SERVICEREGION$" -I "$_SERVICEINDICATEURS$" -a "$_SERVICEANNEES$" -c "$_SERVICECRITICAL$"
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
readonly API="https://www.sentiweb.fr/api/v1/datasets/rest/incidence"
readonly DUREE_CACHE=21600
export LC_ALL=C

declare -A NUMERO=([ira]=25 [diarrhee]=6 [varicelle]=7)
declare -A LIBELLE=([ira]="IRA" [diarrhee]="diarrhée" [varicelle]="varicelle")
readonly ORDRE="ira diarrhee varicelle"

afficher_aide() {
    echo "Usage : $(basename "$0") [-R <code région>] [-I <indicateurs>] [-a <années>] [-c <multiple>] [-t <timeout>]"
    echo ""
    echo "  -R  Code INSEE de la région (défaut: 53, Bretagne)"
    echo "  -I  Indicateurs suivis, séparés par des virgules : ${ORDRE// /, } (défaut: tous)"
    echo "  -a  Années d'historique pour le seuil épidémique (défaut: 10)"
    echo "  -c  CRITICAL quand l'incidence dépasse ce multiple du seuil (défaut: aucun)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 30)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Lundi d'une semaine ISO (AAAASS) au format JJ/MM
lundi_semaine() {
    local annee=${1:0:4} semaine=$((10#${1:4:2})) dow
    dow=$(date -d "${annee}-01-04" +%u)
    date -d "${annee}-01-04 -$(( dow - 1 )) days +$(( semaine - 1 )) weeks" +%d/%m
}

region=53
indicateurs=""
annees=10
multiple=""
timeout=30

while getopts "R:I:a:c:t:h" opt; do
    case $opt in
        R) region="${OPTARG:-$region}" ;;
        I) indicateurs="$OPTARG" ;;
        a) annees="${OPTARG:-$annees}" ;;
        c) multiple="$OPTARG" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$region" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Code région invalide : ${region}"; exit $UNKNOWN; }
[[ "$annees" =~ ^[0-9]+$ ]] && (( annees >= 3 )) || { echo "UNKNOWN - Historique invalide (3 ans minimum)"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }
suivis=()
IFS=', ' read -ra liste <<< "${indicateurs:-$ORDRE}"
for i in "${liste[@]}"; do
    [[ -z "$i" ]] && continue
    [[ -n "${NUMERO[$i]:-}" ]] || { echo "UNKNOWN - Indicateur inconnu : ${i} (${ORDRE// /, })"; exit $UNKNOWN; }
    suivis+=("$i")
done

etat=$OK
details=()
perfdata=""
nom_region=""
semaine_ref=""
for i in "${suivis[@]}"; do
    cache="/var/tmp/centreon_sentinelles_${NUMERO[$i]}.json"
    if [[ ! -s "$cache" || $(( $(date +%s) - $(stat -c %Y "$cache") )) -gt $DUREE_CACHE ]]; then
        json=$(curl -s --max-time "$timeout" "${API}?indicator=${NUMERO[$i]}&geo=RDD&span=all" 2>/dev/null)
        if jq -e '.data | length > 0' <<< "$json" &>/dev/null; then
            printf '%s' "$json" > "${cache}.$$" && mv -f "${cache}.$$" "$cache"
        elif [[ ! -s "$cache" ]]; then
            echo "UNKNOWN - API Sentinelles injoignable ou réponse vide (${LIBELLE[$i]}) : $(jq -r '.message // empty' <<< "$json" 2>/dev/null)"
            exit $UNKNOWN
        fi
    fi
    (( $(date +%s) - $(stat -c %Y "$cache") > 604800 )) && { echo "UNKNOWN - API Sentinelles injoignable depuis le $(date -d "@$(stat -c %Y "$cache")" '+%d/%m %Hh%M')"; exit $UNKNOWN; }
    serie=$(jq -r --argjson r "$region" '.data[] | select(.geo_insee == $r and .inc100 != null) | "\(.week) \(.inc100) \(.geo_name)"' "$cache" | sort -n)
    [[ -z "$serie" ]] && { echo "UNKNOWN - Aucune donnée Sentinelles pour la région ${region} (${LIBELLE[$i]})"; exit $UNKNOWN; }
    [[ -z "$nom_region" ]] && nom_region=$(tail -1 <<< "$serie" | cut -d' ' -f3-)

    # semaine<US>incidence<US>seuil<US>semaines au-dessus d'affilée
    IFS=$'\x1f' read -r semaine incidence seuil affilee <<< "$(awk -v ans="$annees" '
        # Résout le système linéaire 4x4 (équations normales) par élimination de Gauss
        function resoudre(   i, j, k, p, f, tmp) {
            for (i = 1; i <= 4; i++) {
                p = i
                for (k = i + 1; k <= 4; k++) if ((A[k, i] < 0 ? -A[k, i] : A[k, i]) > (A[p, i] < 0 ? -A[p, i] : A[p, i])) p = k
                for (j = 1; j <= 5; j++) { tmp = A[i, j]; A[i, j] = A[p, j]; A[p, j] = tmp }
                if (A[i, i] == 0) return 0
                for (k = i + 1; k <= 4; k++) { f = A[k, i] / A[i, i]; for (j = i; j <= 5; j++) A[k, j] -= f * A[i, j] }
            }
            for (i = 4; i >= 1; i--) { X[i] = A[i, 5]; for (j = i + 1; j <= 4; j++) X[i] -= A[i, j] * X[j]; X[i] /= A[i, i] }
            return 1
        }
        function base(t, k) { return (k == 1) ? 1 : (k == 2) ? t : (k == 3) ? cos(2 * PI * t / 52.18) : sin(2 * PI * t / 52.18) }
        { n++; S[n] = $1; V[n] = $2 }
        END {
            PI = atan2(0, -1)
            debut = (n > ans * 52) ? n - ans * 52 + 1 : 1
            # Retrait des 15 % de semaines les plus hautes (périodes épidémiques)
            m = 0; for (i = debut; i < n; i++) T[++m] = V[i]
            asort(T); coupure = T[int(m * 0.85)]
            for (i = 1; i <= 4; i++) for (j = 1; j <= 5; j++) A[i, j] = 0
            for (i = debut; i < n; i++) {
                if (V[i] > coupure) continue
                t = i - debut
                for (a = 1; a <= 4; a++) { for (b = 1; b <= 4; b++) A[a, b] += base(t, a) * base(t, b); A[a, 5] += base(t, a) * V[i] }
            }
            if (!resoudre()) { print "erreur"; exit }
            q = 0; nb = 0
            for (i = debut; i < n; i++) {
                if (V[i] > coupure) continue
                t = i - debut; p = 0; for (a = 1; a <= 4; a++) p += X[a] * base(t, a)
                q += (V[i] - p) ^ 2; nb++
            }
            sigma = sqrt(q / (nb - 4))
            # Seuil des dernières semaines, et nombre de semaines d affilée au-dessus
            affilee = 0
            for (i = n; i >= debut; i--) {
                t = i - debut; p = 0; for (a = 1; a <= 4; a++) p += X[a] * base(t, a)
                s = p + 1.645 * sigma; if (s < 1) s = 1
                if (i == n) seuil = s
                if (V[i] > s) affilee++; else break
            }
            printf "%s\037%s\037%.0f\037%d", S[n], V[n], seuil, affilee
        }' <<< "$serie")"
    [[ "$semaine" == "erreur" || -z "$seuil" ]] && { echo "UNKNOWN - Seuil épidémique incalculable pour ${LIBELLE[$i]}"; exit $UNKNOWN; }
    semaine_ref=$semaine

    niveau=$OK
    if (( affilee >= 2 )); then
        niveau=$WARNING
        [[ -n "$multiple" ]] && awk -v v="$incidence" -v s="$seuil" -v m="$multiple" 'BEGIN { exit !(v >= s * m) }' && niveau=$CRITICAL
        details+=("${LIBELLE[$i]^^} ${incidence} — ÉPIDÉMIE depuis ${affilee} semaines (seuil ${seuil})")
    elif (( affilee == 1 )); then
        details+=("${LIBELLE[$i]} ${incidence}, au-dessus du seuil de ${seuil} cette semaine")
    else
        details+=("${LIBELLE[$i]} ${incidence} (seuil ${seuil})")
    fi
    (( niveau > etat )) && etat=$niveau
    perfdata+="'${i}'=${incidence};${seuil};$( [[ -n "$multiple" ]] && awk -v s="$seuil" -v m="$multiple" 'BEGIN { printf "%.0f", s * m }');0; "
done

case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
region_affichee=$(sed 's/.*/\L&/; s/\b\(.\)/\u\1/g' <<< "$nom_region")
texte=$(printf '%s / ' "${details[@]}")
echo "${l} - Épidémies en ${region_affichee}, semaine du $(lundi_semaine "$semaine_ref"), cas pour 100 000 habitants : ${texte% / } | ${perfdata% }"
exit "$etat"
