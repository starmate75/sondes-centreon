#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_collecte_dechets.sh
# Description : Rappel de sortie des poubelles d'après les jours de collecte
#               de chaque flux (aucune donnée publique : jours donnés en
#               paramètre). WARNING la veille d'une collecte à partir de -V
#               heures, et le jour même jusqu'au passage (-F) ; OK sinon,
#               avec les prochaines collectes. Une collecte tombant un jour
#               férié (calendrier.api.gouv.fr) est signalée : elle peut être
#               décalée.
# Date        : 2026-10-09
# Version     : 1.2
# Usage       : ./check_collecte_dechets.sh -c "<flux>:<jours>/<flux>:<jours>" [-V <HH:MM>] [-F <HH:MM>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Ordures ménagères lundi et jeudi, tri sélectif mercredi :
#   ./check_collecte_dechets.sh -c "Ordures ménagères:lun,jeu/Tri sélectif:mer"
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_collecte_dechets.sh -c "$_SERVICECOLLECTES$" -V "$_SERVICEVEILLE$" -F "$_SERVICEPASSAGE$"
#   (macros du service, un champ vide = valeur par défaut)
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')
readonly FERIES="https://calendrier.api.gouv.fr/jours-feries/metropole"
readonly JOURS=("" lun mar mer jeu ven sam dim)
readonly NOMS=("" lundi mardi mercredi jeudi vendredi samedi dimanche)

afficher_aide() {
    echo "Usage : $(basename "$0") -c \"<flux>:<jours>/<flux>:<jours>\" [-V <HH:MM>] [-F <HH:MM>] [-t <timeout>]"
    echo ""
    echo "  -c  Collectes : flux et jours (lun mar mer jeu ven sam dim, ou noms entiers), flux séparés par « / » (obligatoire)"
    echo "      ex. \"Ordures ménagères:lun,jeu/Tri sélectif:mer\""
    echo "  -V  Heure du rappel la veille (défaut: 18:00)"
    echo "  -F  Heure de passage du camion le jour de collecte, fin du rappel (défaut: 08:00)"
    echo "  -t  Timeout de l'appel au calendrier des jours fériés (défaut: 10)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Numéro ISO (1 = lundi) d'une abréviation de jour, 0 si inconnue
numero_jour() {
    local i
    for i in 1 2 3 4 5 6 7; do [[ "${JOURS[$i]}" == "${1,,}" ]] && { echo "$i"; return; }; done
    echo 0
}

collectes=""
veille="18:00"
passage="08:00"
timeout=10

while getopts "c:V:F:t:h" opt; do
    case $opt in
        c) collectes="$OPTARG" ;;
        V) veille="${OPTARG:-$veille}" ;;
        F) passage="${OPTARG:-$passage}" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$collectes" ]] && { echo "UNKNOWN - Collectes manquantes (-c \"flux:jours/flux:jours\")"; exit $UNKNOWN; }
[[ "$veille" =~ ^[0-2][0-9]:[0-5][0-9]$ && "$passage" =~ ^[0-2][0-9]:[0-5][0-9]$ ]] || { echo "UNKNOWN - Heure invalide (-V/-F au format HH:MM)"; exit $UNKNOWN; }

# Flux par jour de la semaine : par_jour[n] = "flux1, flux2"
declare -A par_jour=()
IFS='/' read -ra blocs <<< "$collectes"
for bloc in "${blocs[@]}"; do
    [[ -z "${bloc// }" ]] && continue
    [[ "$bloc" == *:* ]] || { echo "UNKNOWN - Collecte mal formée : « ${bloc} » (flux:jours)"; exit $UNKNOWN; }
    flux=$(sed 's/^ *//; s/ *$//' <<< "${bloc%%:*}")
    IFS=',' read -ra jours <<< "${bloc#*:}"
    for j in "${jours[@]}"; do
        j=${j// /}; j=${j:0:3}
        n=$(numero_jour "$j")
        (( n == 0 )) && { echo "UNKNOWN - Jour inconnu « ${j} » pour ${flux} (lun mar mer jeu ven sam dim)"; exit $UNKNOWN; }
        par_jour[$n]+="${par_jour[$n]:+, }${flux}"
    done
done
(( ${#par_jour[@]} == 0 )) && { echo "UNKNOWN - Aucun jour de collecte"; exit $UNKNOWN; }

annee=$(date +%Y)
feries=$( { curl -s --max-time "$timeout" "${FERIES}/${annee}.json"; curl -s --max-time "$timeout" "${FERIES}/$(( annee + 1 )).json"; } 2>/dev/null | jq -rs 'map(keys[]) | .[]' 2>/dev/null)

aujourdhui=$(date +%F)
demain=$(date -d tomorrow +%F)
maintenant=$(date +%H:%M)
n_auj=$(date +%u)
n_dem=$(date -d tomorrow +%u)

ferie() { grep -qx "$1" <<< "$feries" && echo " (jour férié : collecte peut-être décalée)"; }

# Prochaines collectes sur 7 jours, pour le message
prochaines=()
for d in 0 1 2 3 4 5 6 7; do
    jour=$(date -d "+${d} day" +%F)
    n=$(date -d "$jour" +%u)
    [[ -z "${par_jour[$n]:-}" ]] && continue
    (( d == 0 )) && [[ ! "$maintenant" < "$passage" ]] && continue
    case $d in
        0) quand="aujourd'hui" ;;
        1) quand="demain" ;;
        *) quand="${NOMS[$n]} $(date -d "$jour" +%d/%m)" ;;
    esac
    prochaines+=("${par_jour[$n]} ${quand}$(ferie "$jour")")
    (( ${#prochaines[@]} >= 3 )) && break
done
liste=$(printf '%s / ' "${prochaines[@]}")
liste=${liste% / }

# Rappel : veille au soir, ou jour de collecte avant le passage
if [[ -n "${par_jour[$n_auj]:-}" && "$maintenant" < "$passage" ]]; then
    echo "WARNING - Collecte CE MATIN : ${par_jour[$n_auj]}, passage vers ${passage/:/h}$(ferie "$aujourdhui") — prochaines : ${liste} | 'rappel'=1;1;;0;1"
    exit $WARNING
fi
if [[ -n "${par_jour[$n_dem]:-}" && ! "$maintenant" < "$veille" ]]; then
    echo "WARNING - Sortir ce soir : ${par_jour[$n_dem]} (collecte demain ${NOMS[$n_dem]} matin)$(ferie "$demain") — prochaines : ${liste} | 'rappel'=1;1;;0;1"
    exit $WARNING
fi
echo "OK - Prochaines collectes : ${liste} | 'rappel'=0;1;;0;1"
exit $OK
