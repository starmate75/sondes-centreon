#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_qualite_eau_potable.sh
# Description : Conformité de l'eau du robinet d'une commune d'après le
#               dernier contrôle sanitaire de l'ARS de chaque réseau de
#               distribution (Hub'Eau qualité de l'eau potable, sans clé).
#               Limite de qualité dépassée (bactériologique ou physico-
#               chimique, risque sanitaire) → CRITICAL ; référence de
#               qualité dépassée (indicateur de fonctionnement) → WARNING.
#               Hub'Eau ne publie les résultats qu'une fois par mois
#               environ : contrôler une fois par jour suffit.
# Date        : 2026-12-22
# Version     : 1.3
# Usage       : ./check_qualite_eau_potable.sh -i <code_insee> [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Quimperlé :
#   ./check_qualite_eau_potable.sh -i 29233
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_qualite_eau_potable.sh -i "$_HOSTINSEE$"
#   (macro de l'hôte)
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
readonly API="https://hubeau.eaufrance.fr/api/v1/qualite_eau_potable"

afficher_aide() {
    echo "Usage : $(basename "$0") -i <code_insee> [-t <timeout>]"
    echo ""
    echo "  -i  Code INSEE de la commune, ex. 29233 pour Quimperlé (obligatoire)"
    echo "  -t  Budget total des appels HTTP en secondes (défaut: 50 ; le moteur tue la sonde à 60)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

insee=""
timeout=50

while getopts "i:t:h" opt; do
    case $opt in
        i) insee="$OPTARG" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

# Budget global partagé par tous les appels HTTP : le moteur tue la sonde à
# 60 s (service_check_timeout), elle doit sortir en UNKNOWN explicite avant
[[ "$timeout" =~ ^[0-9]+$ && $timeout -gt 0 ]] || { echo "UNKNOWN - Timeout invalide (-t en secondes)"; exit $UNKNOWN; }
readonly ECHEANCE=$(( SECONDS + timeout ))

# Secondes restantes avant l'échéance (1 au minimum, pour que curl échoue proprement)
reste() {
    local r=$(( ECHEANCE - SECONDS ))
    (( r < 1 )) && r=1
    echo "$r"
}

[[ "$insee" =~ ^[0-9][0-9AB][0-9]{3}$ ]] || { echo "UNKNOWN - Code INSEE manquant ou invalide (-i)"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

# Réseaux (UDI) desservant la commune l'année la plus récente, puis dernier
# prélèvement de chacun : interroger par commune mélangerait des dizaines de
# lignes par prélèvement et tronquerait les autres réseaux.
udi=$(curl -s --max-time "$(reste)" "${API}/communes_udi?code_commune=${insee}&size=100" 2>/dev/null)
code=$?
[[ $code -ne 0 || -z "$udi" ]] && { echo "UNKNOWN - API Hub'Eau injoignable (curl exit ${code})"; exit $UNKNOWN; }
reseaux=$(jq -r '.data | (map(.annee) | max) as $a | map(select(.annee == $a) | .code_reseau) | unique[]' <<< "$udi" 2>/dev/null)
[[ -z "$reseaux" ]] && { echo "UNKNOWN - Aucun réseau de distribution connu pour la commune ${insee}"; exit $UNKNOWN; }

# Ligne par réseau : gravité<US>date<US>réseau<US>conclusion (2 = limite, 1 = référence)
resultat=""
illisibles=""
for reseau in $reseaux; do
    json=$(curl -s --max-time "$(reste)" "${API}/resultats_dis?code_reseau=${reseau}&size=100&sort=desc&fields=code_prelevement,date_prelevement,nom_reseau,conclusion_conformite_prelevement,conformite_limites_bact_prelevement,conformite_limites_pc_prelevement,conformite_references_bact_prelevement,conformite_references_pc_prelevement" 2>/dev/null)
    jq -e '.data | type == "array"' <<< "$json" &>/dev/null || { illisibles+="${illisibles:+, }${reseau}"; continue; }
    ligne=$(jq -r --arg r "$reseau" '
        .data | max_by(.date_prelevement) // empty
        | (if .conformite_limites_bact_prelevement == "N" or .conformite_limites_pc_prelevement == "N" then 2
           elif .conformite_references_bact_prelevement == "N" or .conformite_references_pc_prelevement == "N" then 1
           else 0 end) as $g
        | [$g, .date_prelevement[0:10], (.nom_reseau | if type == "array" then .[0] else . end // $r), (.conclusion_conformite_prelevement // "")]
        | map(tostring) | join("\u001f")
    ' <<< "$json" 2>/dev/null)
    [[ -n "$ligne" ]] && resultat+="${ligne}"$'\n'
done
[[ -z "$resultat" ]] && { echo "UNKNOWN - Aucun contrôle sanitaire publié pour la commune ${insee}"; exit $UNKNOWN; }

etat=$OK
details=()
nb=0
while IFS=$'\x1f' read -r gravite jour reseau conclusion; do
    [[ -z "$gravite" ]] && continue
    (( nb++ ))
    (( gravite > etat )) && etat=$gravite
    conclusion=${conclusion//$'\n'/ }
    (( ${#conclusion} > 220 )) && conclusion="${conclusion:0:217}..."
    details+=("${reseau} (contrôle du $(date -d "$jour" +%d/%m/%Y)) : ${conclusion}")
done <<< "$resultat"

gravite_max=$etat
case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
sortie=$(printf '%s / ' "${details[@]}")
if [[ -n "$illisibles" ]]; then
    sortie+="réseau(x) sans réponse : ${illisibles}"
    (( etat == OK )) && { l="UNKNOWN"; etat=$UNKNOWN; }
fi
echo "${l} - ${sortie% / } | 'reseaux'=${nb};;;0 'gravite'=${gravite_max};1;2;0;2"
exit "$etat"
