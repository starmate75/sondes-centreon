#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_horaires_service_public.sh
# Description : Ouvert ou fermé en ce moment, et prochaine ouverture, d'une
#               administration (mairie, préfecture, CAF, impôts, France
#               services…) d'après l'Annuaire de l'administration
#               (api-lannuaire.service-public.fr, sans clé). Les jours fériés
#               (calendrier.api.gouv.fr) comptent comme fermés. Sonde
#               d'information : toujours OK, sauf administration introuvable.
#               Les fermetures exceptionnelles ne sont pas publiées.
# Date        : 2026-10-09
# Version     : 1.2
# Usage       : ./check_horaires_service_public.sh -i <code_insee> -T <type> [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Mairie de Quimperlé :
#   ./check_horaires_service_public.sh -i 29233 -T mairie
#
#   Préfecture du Finistère (à Quimper) :
#   ./check_horaires_service_public.sh -i 29232 -T prefecture
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_horaires_service_public.sh -i "$_SERVICEINSEE$" -T "$_SERVICETYPE$"
#   (macros du service ; INSEE vide = celui de l'hôte via la commande)
#
# =============================================================================

readonly OK=0
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')
readonly API="https://api-lannuaire.service-public.fr/api/explore/v2.1/catalog/datasets/api-lannuaire-administration/records"
readonly FERIES="https://calendrier.api.gouv.fr/jours-feries/metropole"
readonly JOURS=("" Lundi Mardi Mercredi Jeudi Vendredi Samedi Dimanche)
readonly COURTS=("" lun. mar. mer. jeu. ven. sam. dim.)

afficher_aide() {
    echo "Usage : $(basename "$0") -i <code_insee> -T <type> [-t <timeout>]"
    echo ""
    echo "  -i  Code INSEE de la commune où se trouve l'administration (obligatoire)"
    echo "  -T  Type d'administration de l'annuaire : mairie, prefecture, sous_pref, caf,"
    echo "      sip (impôts), france_services, cpam, gendarmerie, police_municipale… (obligatoire)"
    echo "  -t  Timeout des appels HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

insee=""
type_admin=""
timeout=20

while getopts "i:T:t:h" opt; do
    case $opt in
        i) insee="$OPTARG" ;;
        T) type_admin="$OPTARG" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$insee" =~ ^[0-9][0-9AB][0-9]{3}$ ]] || { echo "UNKNOWN - Code INSEE manquant ou invalide (-i)"; exit $UNKNOWN; }
[[ "$type_admin" =~ ^[a-z_]+$ ]] || { echo "UNKNOWN - Type d'administration manquant ou invalide (-T)"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

json=$(curl -s -G --max-time "$timeout" "$API" \
    --data-urlencode "where=code_insee_commune=\"${insee}\" and pivot like \"\\\"${type_admin}\\\"\"" \
    --data-urlencode "select=nom,plage_ouverture" --data-urlencode "limit=5" 2>/dev/null)
code=$?
[[ $code -ne 0 || -z "$json" ]] && { echo "UNKNOWN - Annuaire service-public injoignable (curl exit ${code})"; exit $UNKNOWN; }
nom=$(jq -r '.results[0].nom // empty' <<< "$json" 2>/dev/null)
[[ -z "$nom" ]] && { echo "UNKNOWN - Aucune administration « ${type_admin} » dans la commune ${insee}"; exit $UNKNOWN; }

# Plages : jour_début<US>jour_fin<US>h1<US>f1<US>h2<US>f2<US>commentaire
plages=$(jq -r '.results[0].plage_ouverture // "[]" | fromjson | .[]
    | [.nom_jour_debut, .nom_jour_fin, .valeur_heure_debut_1, .valeur_heure_fin_1, .valeur_heure_debut_2, .valeur_heure_fin_2, (.commentaire // "")]
    | map(. // "" | tostring) | join("\u001f")' <<< "$json" 2>/dev/null)
[[ -z "$plages" ]] && { echo "OK - ${nom} : horaires non publiés dans l'annuaire | 'ouvert'=0;;;0;1"; exit $OK; }

# Jours fériés de l'année en cours et de la suivante
annee=$(date +%Y)
feries=$( { curl -s --max-time "$timeout" "${FERIES}/${annee}.json"; curl -s --max-time "$timeout" "${FERIES}/$(( annee + 1 )).json"; } 2>/dev/null | jq -rs 'map(keys[]) | .[]' 2>/dev/null)

numero_jour() {
    local i
    for i in 1 2 3 4 5 6 7; do [[ "${JOURS[$i]}" == "$1" ]] && { echo "$i"; return; }; done
    echo 0
}

# Créneaux d'ouverture d'une date donnée : "HH:MM HH:MM" par ligne
creneaux_du_jour() {
    local date_j=$1 n debut fin h1 f1 h2 f2 commentaire
    n=$(date -d "$date_j" +%u)
    grep -qx "$date_j" <<< "$feries" && return
    while IFS=$'\x1f' read -r debut fin h1 f1 h2 f2 commentaire; do
        debut=$(numero_jour "$debut"); fin=$(numero_jour "${fin:-$debut}")
        (( fin == 0 )) && fin=$debut
        (( n >= debut && n <= fin )) || continue
        [[ -n "$h1" && -n "$f1" ]] && echo "${h1:0:5} ${f1:0:5}"
        [[ -n "$h2" && -n "$f2" ]] && echo "${h2:0:5} ${f2:0:5}"
    done <<< "$plages"
}

maintenant=$(date +%H:%M)
aujourdhui=$(date +%F)
ouvert=0
fermeture=""
while read -r h f; do
    [[ -z "$h" ]] && continue
    if [[ ! "$maintenant" < "$h" && "$maintenant" < "$f" ]]; then ouvert=1; fermeture=$f; fi
done <<< "$(creneaux_du_jour "$aujourdhui")"

commentaires=$(cut -d$'\x1f' -f7 <<< "$plages" | grep -v '^$' | sort -u | paste -sd' ' -)
note=""
[[ -n "$commentaires" ]] && note=" (${commentaires})"
ferie=""
grep -qx "$aujourdhui" <<< "$feries" && ferie=" — jour férié"

if (( ouvert )); then
    echo "OK - ${nom} : OUVERT jusqu'à ${fermeture/:/h}${note} | 'ouvert'=1;;;0;1"
    exit $OK
fi

# Prochaine ouverture dans les 14 jours
for decalage in $(seq 0 14); do
    jour=$(date -d "+${decalage} day" +%F)
    while read -r h f; do
        [[ -z "$h" ]] && continue
        (( decalage == 0 )) && [[ ! "$h" > "$maintenant" ]] && continue
        if (( decalage == 0 )); then quand="aujourd'hui"
        elif (( decalage == 1 )); then quand="demain"
        else quand="${COURTS[$(date -d "$jour" +%u)]} $(date -d "$jour" +%d/%m)"; fi
        echo "OK - ${nom} : FERMÉ${ferie}, rouvre ${quand} à ${h/:/h}${note} | 'ouvert'=0;;;0;1"
        exit $OK
    done <<< "$(creneaux_du_jour "$jour")"
done
echo "OK - ${nom} : FERMÉ, aucune ouverture publiée dans les 14 jours${note} | 'ouvert'=0;;;0;1"
exit $OK
