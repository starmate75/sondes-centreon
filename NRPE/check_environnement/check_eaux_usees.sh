#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_eaux_usees.sh
# Description : Circulation du Covid-19 mesurée dans les eaux usées (réseau
#               SUM'Eau de Santé publique France, portail Odissé, sans clé,
#               hebdomadaire, environ deux semaines de décalage). Indicateur
#               = virus SARS-CoV-2 rapporté à l'azote ammoniacal, sans unité
#               parlante : la sonde le situe donc dans son propre historique
#               (rang centile parmi toutes les semaines publiées) et donne
#               la tendance sur 1 et 4 semaines. Indicateur régional
#               (agrégat pondéré des stations de la région) ou station
#               (Brest, Rennes, Saint-Brieuc pour la Bretagne : aucune station
#               dans le Finistère sud ni le Morbihan).
#               Cache : /var/tmp/centreon_sumeau.csv (6 h).
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_eaux_usees.sh [-S <indicateur>] [-w <centile>] [-c <centile>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Indicateur régional Bretagne :
#   ./check_eaux_usees.sh
#
#   Station de Brest, alerte plus tôt :
#   ./check_eaux_usees.sh -S steu_de_brest_zone_portuaire -w 60 -c 80
#
#   Liste des indicateurs disponibles :
#   ./check_eaux_usees.sh -S liste
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_eaux_usees.sh -S "$_SERVICESTATION$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly API="https://odisse.santepubliquefrance.fr/api/explore/v2.1/catalog/datasets/sum-eau-indicateurs"
readonly CACHE="/var/tmp/centreon_sumeau.csv"
readonly DUREE_CACHE=21600
export LC_ALL=C

afficher_aide() {
    echo "Usage : $(basename "$0") [-S <indicateur>] [-w <centile>] [-c <centile>] [-t <timeout>]"
    echo ""
    echo "  -S  Indicateur : region_<nom>, national_54 ou une station (défaut: region_bretagne ; « liste » pour tout afficher)"
    echo "  -w  Rang centile WARNING dans l'historique (défaut: 75)"
    echo "  -c  Rang centile CRITICAL dans l'historique (défaut: 90)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 30)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

indicateur="region_bretagne"
seuil_warning=75
seuil_critical=90
timeout=30

while getopts "S:w:c:t:h" opt; do
    case $opt in
        S) indicateur="${OPTARG:-$indicateur}" ;;
        w) seuil_warning="${OPTARG:-$seuil_warning}" ;;
        c) seuil_critical="${OPTARG:-$seuil_critical}" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

if [[ ! -s "$CACHE" || $(( $(date +%s) - $(stat -c %Y "$CACHE") )) -gt $DUREE_CACHE ]]; then
    csv=$(curl -s --max-time "$timeout" "${API}/exports/csv?order_by=semaine&delimiter=%3B" 2>/dev/null | sed '1s/^\xEF\xBB\xBF//')
    if [[ "$csv" == semaine\;* || "$csv" == date_complet\;* ]]; then
        printf '%s\n' "$csv" > "${CACHE}.$$" && mv -f "${CACHE}.$$" "$CACHE"
    elif [[ ! -s "$CACHE" ]]; then
        echo "UNKNOWN - Portail Odissé injoignable ou réponse inattendue"
        exit $UNKNOWN
    fi
fi
(( $(date +%s) - $(stat -c %Y "$CACHE") > 604800 )) && { echo "UNKNOWN - Portail Odissé injoignable depuis le $(date -d "@$(stat -c %Y "$CACHE")" '+%d/%m %Hh%M')"; exit $UNKNOWN; }

if [[ "$indicateur" == "liste" ]]; then
    echo "Indicateurs disponibles : $(head -1 "$CACHE" | tr ';' '\n' | /usr/bin/grep -vE '^(semaine|date_complet)$' | paste -sd' ')"
    exit $UNKNOWN
fi
colonne=$(head -1 "$CACHE" | tr ';' '\n' | /usr/bin/grep -nx "$indicateur" | cut -d: -f1)
[[ -z "$colonne" ]] && { echo "UNKNOWN - Indicateur inconnu : ${indicateur} (-S liste pour les voir)"; exit $UNKNOWN; }
col_semaine=$(head -1 "$CACHE" | tr ';' '\n' | /usr/bin/grep -nx 'semaine' | cut -d: -f1)
col_date=$(head -1 "$CACHE" | tr ';' '\n' | /usr/bin/grep -nx 'date_complet' | cut -d: -f1)

# date<US>semaine<US>valeur<US>il y a 1 semaine<US>il y a 4 semaines<US>centile<US>maximum<US>date du maximum<US>nb semaines
IFS=$'\x1f' read -r date_s semaine valeur v1 v4 centile maximum date_max nb <<< "$(awk -F';' -v c="$colonne" -v s="$col_semaine" -v d="$col_date" '
    NR > 1 && $c != "" { n++; V[n] = $c; S[n] = $s; D[n] = $d; if ($c + 0 > mx) { mx = $c + 0; dm = $d } }
    END {
        if (n == 0) exit
        inf = 0; for (i = 1; i < n; i++) if (V[i] + 0 < V[n] + 0) inf++
        printf "%s\037%s\037%.0f\037%s\037%s\037%.0f\037%.0f\037%s\037%d", D[n], S[n], V[n], (n > 1) ? V[n - 1] : "", (n > 4) ? V[n - 4] : "", (n > 1) ? 100 * inf / (n - 1) : 0, mx, dm, n
    }' "$CACHE")"
[[ -z "$valeur" ]] && { echo "UNKNOWN - Aucune valeur pour ${indicateur}"; exit $UNKNOWN; }

# Évolution en pourcentage entre deux valeurs
evolution() {
    awk -v a="$1" -v b="$2" 'BEGIN { if (b == "" || b == 0) exit; printf "%+.0f %%", 100 * (a - b) / b }'
}
tendance=""
e1=$(evolution "$valeur" "$v1"); e4=$(evolution "$valeur" "$v4")
[[ -n "$e1" ]] && tendance="${e1} en 1 semaine"
[[ -n "$e4" ]] && tendance+="${tendance:+, }${e4} en 4 semaines"

etat=$(awk -v r="$centile" -v w="$seuil_warning" -v c="$seuil_critical" 'BEGIN { print (r >= c) ? 2 : (r >= w) ? 1 : 0 }')
case $etat in
    2) l="CRITICAL"; niveau="très élevée" ;;
    1) l="WARNING"; niveau="élevée" ;;
    *) l="OK"; niveau=$(awk -v r="$centile" 'BEGIN { print (r < 25) ? "basse" : "modérée" }') ;;
esac
case $indicateur in
    region_*) lieu="en $(sed 's/^region_//; s/_/ /g; s/\b\(.\)/\u\1/g' <<< "$indicateur")" ;;
    national_*) lieu="en France" ;;
    *) lieu="à la station $(sed 's/^steu_de_//; s/_/ /g; s/\b\(.\)/\u\1/g' <<< "$indicateur")" ;;
esac
echo "${l} - Covid dans les eaux usées ${lieu} : circulation ${niveau}, plus haute que ${centile} % des ${nb} semaines suivies (semaine du $(date -d "$date_s" +%d/%m))${tendance:+ — ${tendance}} / pic du $(date -d "$date_max" +%d/%m/%Y) à ${maximum} | 'indicateur'=${valeur};;;0; 'rang_centile'=${centile}%;${seuil_warning};${seuil_critical};0;100"
exit "$etat"
