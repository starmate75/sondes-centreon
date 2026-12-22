#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ventes_immobilieres.sh
# Description : Ventes de maisons et d'appartements autour d'une adresse,
#               d'après les Demandes de valeurs foncières (DVF, DGFiP,
#               version géolocalisée Etalab, sans clé). Publication
#               semestrielle (avril et octobre) : les ventes les plus
#               récentes ont 6 à 9 mois. La fenêtre de -m mois se cale donc
#               sur la dernière vente publiée, pas sur la date du jour.
#               Prix au m² sur surface bâtie, calculé seulement pour une
#               vente d'un seul logement (un lot de plusieurs biens n'a
#               qu'un prix global) ; médiane du rayon et de la commune.
#               Sonde d'information : toujours OK, la liste des ventes est
#               dans la sortie longue.
#               Cache : /var/tmp/centreon_dvf_<insee>_<année>.csv (7 jours).
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_ventes_immobilieres.sh -l <lat,lon> -C <insee,…> [-r <mètres>] [-m <mois>] [-T <types>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Centre de Quimperlé, rayon de 500 m, 12 derniers mois publiés :
#   ./check_ventes_immobilieres.sh -l 47.8725,-3.5547 -C 29233
#
#   Maisons seulement, rayon de 1 km, 24 mois :
#   ./check_ventes_immobilieres.sh -l 47.8725,-3.5547 -C 29233 -r 1000 -m 24 -T maison
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_ventes_immobilieres.sh -l "$_SERVICEPOSITION$" -C "$_SERVICECOMMUNES$" -r "$_SERVICERAYON$" -m "$_SERVICEMOIS$" -T "$_SERVICETYPES$"
#   (macros du service, un champ vide = valeur par défaut)
#
# =============================================================================

readonly OK=0
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')
readonly SOURCE="https://files.data.gouv.fr/geo-dvf/latest/csv"
readonly DUREE_CACHE=604800
export LC_ALL=C

afficher_aide() {
    echo "Usage : $(basename "$0") -l <lat,lon> -C <insee,…> [-r <mètres>] [-m <mois>] [-T <types>] [-t <timeout>]"
    echo ""
    echo "  -l  Position de référence, latitude,longitude (obligatoire)"
    echo "  -C  Codes INSEE des communes à lire, séparés par des virgules (obligatoire)"
    echo "  -r  Rayon en mètres (défaut: 500)"
    echo "  -m  Fenêtre en mois avant la dernière vente publiée (défaut: 12)"
    echo "  -T  Types de biens : maison, appartement ou maison,appartement (défaut: les deux)"
    echo "  -t  Timeout de chaque téléchargement en secondes (défaut: 30)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

position=""
communes=""
rayon=500
mois=12
types="maison,appartement"
timeout=30

while getopts "l:C:r:m:T:t:h" opt; do
    case $opt in
        l) position="$OPTARG" ;;
        C) communes="$OPTARG" ;;
        r) rayon="${OPTARG:-$rayon}" ;;
        m) mois="${OPTARG:-$mois}" ;;
        T) types="${OPTARG:-$types}" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$position" =~ ^(-?[0-9.]+),(-?[0-9.]+)$ ]] || { echo "UNKNOWN - Position manquante ou invalide (-l latitude,longitude)"; exit $UNKNOWN; }
latitude=${BASH_REMATCH[1]}
longitude=${BASH_REMATCH[2]}
[[ "$communes" =~ ^[0-9AB]{5}(,[0-9AB]{5})*$ ]] || { echo "UNKNOWN - Codes INSEE manquants ou invalides (-C 29233,…)"; exit $UNKNOWN; }
[[ "$rayon" =~ ^[0-9]+$ && "$mois" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Rayon ou nombre de mois invalide"; exit $UNKNOWN; }
filtre_types=""
IFS=',' read -ra liste <<< "$types"
for t in "${liste[@]}"; do
    case $t in
        maison) filtre_types+="Maison," ;;
        appartement) filtre_types+="Appartement," ;;
        *) echo "UNKNOWN - Type de bien inconnu : ${t} (maison, appartement)"; exit $UNKNOWN ;;
    esac
done

# Fichiers des deux dernières années publiées, par commune
fichiers=()
annee_courante=$(date +%Y)
IFS=',' read -ra liste <<< "$communes"
for insee in "${liste[@]}"; do
    dept=${insee:0:2}
    [[ "$dept" == "97" ]] && dept=${insee:0:3}
    trouves=0
    for (( annee = annee_courante; annee >= annee_courante - 3 && trouves < 2; annee-- )); do
        cache="/var/tmp/centreon_dvf_${insee}_${annee}.csv"
        if [[ ! -s "$cache" || $(( $(date +%s) - $(stat -c %Y "$cache") )) -gt $DUREE_CACHE ]]; then
            # Budget commun à tous les fichiers : Centreon coupe la sonde à 60 s
            reste=$(( 45 - SECONDS )); (( reste > timeout )) && reste=$timeout
            if (( reste > 0 )) && curl -sfL --max-time "$reste" -o "${cache}.$$" "${SOURCE}/${annee}/communes/${dept}/${insee}.csv" 2>/dev/null && head -c 11 "${cache}.$$" | /usr/bin/grep -q '^id_mutation'; then
                mv -f "${cache}.$$" "$cache"
            else
                rm -f "${cache}.$$"
                # Année pas encore publiée : on garde l'ancien cache s'il existe, sinon on passe à la précédente
                [[ -s "$cache" ]] || continue
            fi
        fi
        fichiers+=("$cache")
        (( trouves++ ))
    done
done
(( ${#fichiers[@]} == 0 )) && { echo "UNKNOWN - Aucun fichier DVF téléchargeable pour ${communes}"; exit $UNKNOWN; }

# Une ligne par vente retenue : date<US>adresse<US>type<US>surface<US>prix<US>prix_m2<US>distance<US>dans_rayon
# puis une ligne finale : FIN<US>dernière date publiée<US>médiane commune
ventes=$(awk -F',' -v la="$latitude" -v lo="$longitude" -v rayon="$rayon" -v mois="$mois" -v types="$filtre_types" '
    # Remise en forme d une voie DVF (« RTE DE LA GARE » → « route de la Gare »)
    function voie(v,   n, i, m, r, mot) {
        split("RUE:rue AV:avenue BD:boulevard RTE:route IMP:impasse ALL:allée CHE:chemin PL:place QUAI:quai LOT:lotissement RES:résidence SQ:square CRS:cours PAS:passage", tb, " ")
        for (i in tb) { split(tb[i], p, ":"); TYPE[p[1]] = p[2] }
        n = split(v, m, " "); r = ""
        for (i = 1; i <= n; i++) {
            mot = m[i]
            if (i == 1 && (mot in TYPE)) mot = TYPE[mot]
            else if (mot == "D" || mot == "L") { r = r " " tolower(mot) "\047"; continue }
            else if (mot ~ /^(DE|DU|DES|LA|LE|LES|AUX|ET)$/) mot = tolower(mot)
            else mot = substr(mot, 1, 1) tolower(substr(mot, 2))
            r = r ((r == "" || r ~ /\047$/) ? "" : " ") mot
        }
        return r
    }
    function mediane(tab, n,   t, i) { if (n == 0) return 0; for (i = 1; i <= n; i++) t[i] = tab[i]; asort(t); return (n % 2) ? t[(n + 1) / 2] : (t[n / 2] + t[n / 2 + 1]) / 2 }
    FNR == 1 { next }
    $4 != "Vente" && $4 != "Vente en l\047état futur d\047achèvement" && $4 != "Adjudication" { next }
    {
        id = $1
        if ($2 > derniere) derniere = $2
        DATE[id] = $2; PRIX[id] = $5
        if ($31 == "Maison" || $31 == "Appartement") {
            NB[id]++
            TYP[id] = $31; SURF[id] += $32
            if ($6 != "" || ADR[id] == "") ADR[id] = ($6 != "" ? $6 ($7 != "" ? " " tolower($7) : "") " " : "") voie($8)
            if ($39 != "") { LON[id] = $39; LAT[id] = $40 }
        }
    }
    END {
        split(derniere, d, "-"); am = d[1] * 12 + d[2] - 1 - mois
        debut = sprintf("%04d-%02d-%s", int(am / 12), am % 12 + 1, d[3])
        pi = atan2(0, -1)
        for (id in NB) {
            if (DATE[id] <= debut || index(types, TYP[id] ",") == 0) continue
            pm2 = (NB[id] == 1 && SURF[id] > 0 && PRIX[id] > 0) ? PRIX[id] / SURF[id] : 0
            if (pm2 > 0) { nc++; C[nc] = pm2 }
            if (LAT[id] == "") continue
            dy = (LAT[id] - la) * 111195; dx = (LON[id] - lo) * 111195 * cos(la * pi / 180)
            dist = sqrt(dx * dx + dy * dy)
            if (dist > rayon) continue
            printf "%s\037%s\037%s\037%s\037%.0f\037%.0f\037%.0f\037%d\n", DATE[id], ADR[id], (NB[id] > 1 ? NB[id] " logements" : tolower(TYP[id])), (NB[id] == 1 ? SURF[id] : ""), PRIX[id], pm2, dist, NB[id]
        }
        printf "FIN\037%s\037%.0f\037%d\n", derniere, mediane(C, nc), nc
    }' "${fichiers[@]}" | sort -r)

fin=$(/usr/bin/grep '^FIN' <<< "$ventes")
ventes=$(/usr/bin/grep -v '^FIN' <<< "$ventes")
IFS=$'\x1f' read -r _ derniere mediane_commune nb_commune <<< "$fin"
[[ -z "$derniere" ]] && { echo "UNKNOWN - Aucune vente dans les fichiers DVF de ${communes}"; exit $UNKNOWN; }

# Nombre en euros avec espaces de milliers
euros() {
    awk -v n="$1" 'BEGIN { s = sprintf("%.0f", n); r = ""; while (length(s) > 3) { r = " " substr(s, length(s) - 2) r; s = substr(s, 1, length(s) - 3) } print s r " €" }'
}

nb=0
liste_m2=()
longue=""
while IFS=$'\x1f' read -r date adresse type surface prix pm2 dist _; do
    [[ -z "$date" ]] && continue
    (( nb++ ))
    (( pm2 > 0 )) && liste_m2+=("$pm2")
    ligne="$(date -d "$date" +%d/%m/%Y) — ${adresse}, ${type}${surface:+ ${surface} m²}, $(euros "$prix")"
    (( pm2 > 0 )) && ligne+=" ($(euros "$pm2")/m²)"
    ligne+=", à ${dist} m"
    longue+="${ligne}"$'\n'
    (( nb == 1 )) && derniere_vente="${adresse}, ${type}${surface:+ ${surface} m²}, $(euros "$prix") le $(date -d "$date" +%d/%m/%Y)"
done <<< "$ventes"

mediane_rayon=0
if (( ${#liste_m2[@]} > 0 )); then
    mediane_rayon=$(printf '%s\n' "${liste_m2[@]}" | sort -n | awk '{ t[NR] = $1 } END { printf "%.0f", (NR % 2) ? t[(NR + 1) / 2] : (t[NR / 2] + t[NR / 2 + 1]) / 2 }')
fi

periode="sur les ${mois} mois publiés (jusqu'au $(date -d "$derniere" +%d/%m/%Y))"
if (( nb == 0 )); then
    texte="Aucune vente à moins de ${rayon} m ${periode}"
else
    texte="${nb} vente(s) à moins de ${rayon} m ${periode}"
    (( mediane_rayon > 0 )) && texte+=", médiane $(euros "$mediane_rayon")/m²"
fi
(( mediane_commune > 0 )) && texte+=" (commune : $(euros "$mediane_commune")/m² sur ${nb_commune} ventes)"
(( nb > 0 )) && texte+=" — dernière : ${derniere_vente}"
echo "OK - ${texte} | 'ventes'=${nb};;;0; 'prix_m2_rayon'=${mediane_rayon};;;0; 'prix_m2_commune'=${mediane_commune};;;0;"
[[ -n "$longue" ]] && printf '%s' "$longue"
exit $OK
