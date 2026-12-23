#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_lignes_idfm.sh
# Description : Incidents en cours sur une ligne d'Île-de-France (métro,
#               RER, Transilien, tram, bus) d'après l'API « Messages Info
#               Trafic – Requête globale » de PRIM (Île-de-France Mobilités,
#               clé gratuite). Seuls comptent les incidents qui gênent les
#               trains : trafic interrompu sur la ligne → CRITICAL ; trafic
#               perturbé, ralenti, train stationné, ou incident limité à des
#               stations → WARNING. Travaux, informations (manifestations,
#               événements) et interruptions programmées sont ignorés.
#               La réponse (1,3 Mo, tout le réseau) est partagée 3 min entre
#               les services pour tenir dans le quota de PRIM.
#               « Arrêt(s) non desservi(s) » reste un WARNING même publié
#               BLOQUANTE sur la ligne : le bus est dévié, il roule.
#               Les emojis des titres sont retirés (centreon_storage en utf8mb3).
# Date        : 2026-12-23
# Version     : 1.4
# Usage       : ./check_lignes_idfm.sh -l <id_ligne> [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Métro 13 (identifiant du référentiel des lignes IDFM) :
#   ./check_lignes_idfm.sh -l C01383
#
#   RER B :
#   ./check_lignes_idfm.sh -l C01743
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_lignes_idfm.sh -l "$_SERVICELIGNE$"
#   (macros du service, un champ vide = valeur par défaut)
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly CREDS_FILE="/etc/centreon/prim_credentials.conf"
readonly API="https://prim.iledefrance-mobilites.fr/marketplace/disruptions_bulk/disruptions/v2"
readonly CACHE="/var/tmp/prim_disruptions.json"
readonly AGE_CACHE_MAX=180

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    echo "Usage : $(basename "$0") -l <id_ligne> [-t <timeout>]"
    echo ""
    echo "  -l  Identifiant IDFM de la ligne, ex. C01383 (métro 13), C01743 (RER B) (obligatoire)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 30)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Prérequis : ${CREDS_FILE} contenant PRIM_CLE"
    exit $UNKNOWN
}

ligne=""
timeout=30

while getopts "l:t:h" opt; do
    case $opt in
        l) ligne="${OPTARG#line:IDFM:}" ;;

        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$ligne" =~ ^C[0-9]{5}$ ]] || { echo "UNKNOWN - Identifiant de ligne manquant ou invalide (-l, ex. C01383)"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }
[[ -r "$CREDS_FILE" ]] || { echo "UNKNOWN - Fichier de clé PRIM illisible : ${CREDS_FILE}"; exit $UNKNOWN; }
source "$CREDS_FILE"
[[ -z "${PRIM_CLE:-}" ]] && { echo "UNKNOWN - Variable PRIM_CLE absente de ${CREDS_FILE}"; exit $UNKNOWN; }

# Un seul téléchargement à la fois pour tous les services ; les autres
# attendent puis lisent la copie fraîche
exec 9>"${CACHE}.lock"
flock -w 25 9 || { echo "UNKNOWN - Verrou du cache PRIM non obtenu en 25 s"; exit $UNKNOWN; }
if [[ ! -s "$CACHE" ]] || (( $(date +%s) - $(stat -c %Y "$CACHE") > AGE_CACHE_MAX )); then
    code_http=$(curl -s --max-time "$timeout" --config <(option_curl header "apikey: ${PRIM_CLE}") -o "${CACHE}.$$" -w '%{http_code}' "$API" 2>/dev/null)
    code=$?
    if [[ $code -ne 0 || "$code_http" != "200" ]] || ! jq -e '.lines' "${CACHE}.$$" &>/dev/null; then
        message=$(jq -r '.message // empty' "${CACHE}.$$" 2>/dev/null)
        rm -f "${CACHE}.$$"
        echo "UNKNOWN - API PRIM : curl exit ${code}, HTTP ${code_http:-?}${message:+ (${message})}"
        exit $UNKNOWN
    fi
    chmod 644 "${CACHE}.$$" 2>/dev/null
    mv -f "${CACHE}.$$" "$CACHE"
fi
flock -u 9

# Les périodes PRIM sont en heure de Paris, format AAAAMMJJTHHMMSS
maintenant=$(TZ=Europe/Paris date +%Y%m%dT%H%M%S)

# Une ligne par incident actif : gravité<US>portée<US>titre
# gravité : 2 = interrompu sur la ligne, 1 = perturbé ou limité à des stations
# Emojis des titres (hors plan multilingue de base) retirés : la colonne output
# de centreon_storage est en utf8mb3 et le broker rejette alors tout le lot
# d'écritures en cours, pas seulement ce service
resultat=$(jq -r --arg id "line:IDFM:${ligne}" --arg now "$maintenant" '
    (.disruptions | map({(.id): .}) | add) as $d
    | [.lines[] | select(.id == $id)][0] as $l
    | if $l == null then "ABSENTE"
      else
        "NOM\u001f\($l.mode // "")\u001f\($l.shortName // $l.name // "")",
        ([ $l.impactedObjects[]? | . as $o | .disruptionIds[]? | {id: ., type: $o.type, lieu: $o.name} ]
         | group_by(.id)[]
         | {id: .[0].id, ligne: any(.[]; .type == "line"), lieux: [.[] | select(.type != "line") | .lieu] | unique}
         | . as $i | $d[$i.id] // empty
         | select(.cause == "PERTURBATION" and (.severity == "BLOQUANTE" or .severity == "PERTURBEE"))
         | select(any(.applicationPeriods[]?; .begin <= $now and .end >= $now))
         | [(if .severity == "BLOQUANTE" and $i.ligne
                and (.title | test("non desservi"; "i") | not) then 2 else 1 end),
            (if $i.ligne then "ligne" else ($i.lieux | join(", ")) end),
            (.title | sub("^[^:]{1,40}: *"; "") | explode | map(select(. < 65536)) | implode
             | sub("^ +"; ""))]
         | map(tostring) | join("\u001f"))
      end
' "$CACHE" 2>/dev/null)

[[ -z "$resultat" ]] && { echo "UNKNOWN - Réponse PRIM illisible"; exit $UNKNOWN; }
if [[ "$resultat" == "ABSENTE" ]]; then
    echo "OK - Aucun incident publié pour la ligne ${ligne} | 'incidents'=0;;;0 'gravite'=0;1;2;0;2"
    exit $OK
fi

IFS=$'\x1f' read -r _ mode nom <<< "$(grep -m1 '^NOM' <<< "$resultat")"
case $mode in
    Metro) libelle_ligne="Métro ${nom}" ;;
    RapidTransit) libelle_ligne="RER ${nom}" ;;
    LocalTrain|Train) libelle_ligne="Ligne ${nom}" ;;
    Tramway) libelle_ligne="Tram ${nom}" ;;
    *) libelle_ligne="${mode} ${nom}" ;;
esac

# Un même incident publié pour plusieurs stations : un seul titre,
# stations regroupées
etat=$OK
nb=0
details=()
declare -A lieux=() vus=()
ordre=()
while IFS=$'\x1f' read -r gravite portee titre; do
    [[ -z "$gravite" || "$gravite" == "NOM" ]] && continue
    cle="${gravite}"$'\x1f'"${titre}"
    [[ -z "${vus[$cle]+x}" ]] && { vus[$cle]=1; ordre+=("$cle"); (( nb++ )); }
    [[ "$portee" != "ligne" && -n "$portee" ]] && lieux[$cle]+="${lieux[$cle]:+, }${portee}"
done <<< "$resultat"
for cle in "${ordre[@]}"; do
    IFS=$'\x1f' read -r gravite titre <<< "$cle"
    lieu=""
    [[ -n "${lieux[$cle]:-}" ]] && lieu=" [${lieux[$cle]}]"
    if (( gravite == 2 )); then details+=("INTERROMPU : ${titre}${lieu}"); etat=$CRITICAL
    else details+=("${titre}${lieu}"); (( etat < WARNING )) && etat=$WARNING; fi
done
texte=$(printf '%s / ' "${details[@]}")
texte=${texte% / }
[[ -z "$texte" ]] && texte="trafic normal, aucun incident en cours"

case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
echo "${l} - ${libelle_ligne} : ${texte} | 'incidents'=${nb};;;0 'gravite'=${etat};1;2;0;2"
exit "$etat"
