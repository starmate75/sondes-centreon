#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : collecte_sewan_canaux.sh
# Description : Collecteur d'occupation des canaux des trunks SIP Sewan. L'API
#               n'expose aucune mesure temps réel de canaux occupés — seule
#               getTrunkStatisticsUrl existe, et elle ne renvoie qu'une URL de
#               portail. L'occupation est donc RECONSTRUITE a posteriori par
#               balayage des CDR du trunk : chaque appel ouvre un intervalle
#               [début, début+durée[, et le pic de recouvrement sur la fenêtre
#               donne le nombre maximum de canaux simultanément pris. C'est une
#               mesure de fenêtre écoulée, pas un instantané : un pic de
#               saturation de trois minutes est vu, mais avec le retard de la
#               fenêtre. Les CDR de trunk ne s'obtiennent qu'en nommant les
#               comptes SIP des trunks (cdrAuths) : ils sont lus par
#               getTrunkSIPAccountNames, comme l'a indiqué le support Sewan, et
#               chaque appel est rattaché à son trunk par ce compte. Dépose un instantané
#               lu par check_sewan_trunk_canaux.
# Date        : 2026-09-01
# Version     : 1.4
# Usage       : ./collecte_sewan_canaux.sh [-o <organizationId>] [-m <minutes>] [-C <conf>] [-d <rep>] [-G <n>] [-p <max>] [-P <n>] [-v]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Occupation des canaux sur la dernière heure :
#   ./collecte_sewan_canaux.sh -m 60
#
#   Parc important : 6 requêtes en parallèle, plafond relevé :
#   ./collecte_sewan_canaux.sh -m 60 -P 6 -p 400
#
#   --- Planification : crontab de centreon-engine, éditée depuis root ---
#   crontab -u centreon-engine -e
#   */10 * * * * /usr/lib/centreon/plugins/collecte_sewan_canaux.sh -m 60 -P 6 -C /etc/centreon/sewan_credentials.conf -d /var/lib/centreon/sewan 2>&1 | logger -t collecte_sewan_canaux
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly TIMEOUT_DEFAUT=60
readonly FENETRE_DEFAUT=60
readonly LIMITE_PAGE_DEFAUT=200
readonly MAX_PAGES_DEFAUT=300
readonly PARALLELISME_DEFAUT=4
readonly GROUPE_DEFAUT=50
readonly TAILLE_LOT=20
readonly STATE_OK=0
readonly STATE_UNKNOWN=3

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-m <minutes>] [-C <conf>] [-d <rep>] [-G <n>] [-p <max>] [-P <n>] [-v]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -m  Fenêtre d'observation en minutes (défaut: ${FENETRE_DEFAUT})"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -d  Répertoire du cache (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -G  Nombre d'identités SIP de trunk par requête de CDR (défaut: ${GROUPE_DEFAUT})"
    echo "  -L  Nombre de CDR par page (défaut: ${LIMITE_PAGE_DEFAUT})"
    echo "  -p  Nombre maximum de pages de CDR rapatriées (défaut: ${MAX_PAGES_DEFAUT})"
    echo "  -P  Nombre de requêtes menées en parallèle (défaut: ${PARALLELISME_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -v  Mode verbeux"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Sortie : <rep>/canaux.json"
    exit 0
}

traduire_erreur_curl() {
    local code=$1
    case $code in
        6)  echo "résolution DNS impossible" ;;
        7)  echo "connexion impossible (flux sortant filtré ou service indisponible)" ;;
        28) echo "timeout, aucune réponse dans le délai imparti" ;;
        35) echo "échec de négociation SSL/TLS" ;;
        52) echo "réponse vide du serveur" ;;
        56) echo "réception réseau échouée (connexion coupée en transfert)" ;;
        60) echo "certificat serveur non vérifiable" ;;
        *)  echo "erreur curl non répertoriée (voir man curl, EXIT CODES)" ;;
    esac
}

fichier_conf="$CONF_DEFAUT"
rep_cache="$REP_CACHE_DEFAUT"
organisation=""
timeout_api="$TIMEOUT_DEFAUT"
fenetre_min="$FENETRE_DEFAUT"
limite_page="$LIMITE_PAGE_DEFAUT"
max_pages="$MAX_PAGES_DEFAUT"
parallelisme="$PARALLELISME_DEFAUT"
taille_groupe="$GROUPE_DEFAUT"
verbeux=0

while getopts "o:m:C:d:G:L:p:P:t:vh" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        m) fenetre_min="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        d) rep_cache="${OPTARG%/}" ;;
        G) taille_groupe="$OPTARG" ;;
        L) limite_page="$OPTARG" ;;
        p) max_pages="$OPTARG" ;;
        P) parallelisme="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        v) verbeux=1 ;;
        h) afficher_aide ;;
        *) echo "Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

journal() { (( verbeux == 1 )) && echo "[$(date '+%H:%M:%S')] $*"; return 0; }

for reglage in fenetre_min limite_page max_pages parallelisme taille_groupe; do
    [[ "${!reglage}" =~ ^[0-9]+$ ]] && (( ${!reglage} >= 1 )) && continue
    echo "ERREUR - Réglage invalide : ${reglage}=${!reglage}"
    exit $STATE_UNKNOWN
done

if ! command -v jq &>/dev/null; then
    echo "ERREUR - la commande jq est requise mais absente"
    exit $STATE_UNKNOWN
fi
if [[ ! -r "$fichier_conf" ]]; then
    echo "ERREUR - Fichier de credentials illisible : ${fichier_conf}"
    exit $STATE_UNKNOWN
fi
# shellcheck source=/dev/null
source "$fichier_conf" 2>/dev/null || {
    echo "ERREUR - Fichier de credentials non exploitable : ${fichier_conf}"
    exit $STATE_UNKNOWN
}
if [[ -z "${SEWAN_TOKEN:-}" && -z "${SEWAN_COOKIE:-}" ]]; then
    echo "ERREUR - Aucun accès renseigné dans ${fichier_conf} (SEWAN_TOKEN ou SEWAN_COOKIE)"
    exit $STATE_UNKNOWN
fi
[[ -z "$organisation" ]] && organisation="${SEWAN_ORGANISATION_ID:-}"
if [[ -z "$organisation" ]]; then
    echo "ERREUR - Organisation Sewan non précisée (-o ou SEWAN_ORGANISATION_ID)"
    exit $STATE_UNKNOWN
fi

# L'UUID seul ne dit rien a l'exploitant qui lit l'alerte : on lui prefere le nom
# declare en conf, et seulement si l'organisation interrogee est bien celle-la —
# un -o vers une filiale afficherait sinon le nom de la maison mere.
etiquette_org="$organisation"
[[ -n "${SEWAN_ORGANISATION_NOM:-}" && "$organisation" == "${SEWAN_ORGANISATION_ID:-}" ]] \
    && etiquette_org="$SEWAN_ORGANISATION_NOM"
[[ -z "${SEWAN_URL_API:-}" ]] && SEWAN_URL_API="https://sophia3.sewan.fr/go/api/graphql/partners"
[[ -z "${SEWAN_ENTETE_AUTH:-}" ]] && SEWAN_ENTETE_AUTH="Authorization: Bearer"

entetes_auth=()
[[ -n "${SEWAN_TOKEN:-}"  ]] && entetes_auth+=(-H "${SEWAN_ENTETE_AUTH} ${SEWAN_TOKEN}")
[[ -n "${SEWAN_COOKIE:-}" ]] && entetes_auth+=(-H "Cookie: ${SEWAN_COOKIE}")

mkdir -p "$rep_cache" 2>/dev/null || {
    echo "ERREUR - Répertoire de cache non créable : ${rep_cache}"
    exit $STATE_UNKNOWN
}

travail=$(mktemp -d "${TMPDIR:-/tmp}/sewan_canaux.XXXXXX") || {
    echo "ERREUR - Répertoire de travail non créable"
    exit $STATE_UNKNOWN
}
trap 'rm -rf "$travail"' EXIT

# ── Inventaire des trunks : capacité déclarée en canaux ─────────────────────
readonly REQ_TRUNKS='query($org: UUID!, $p: Pagination) {
  trunk {
    listTrunks(organizationId: $org, pagination: $p) {
      edges { trunkId name status channels pai }
      pageInfo { count nbPage page }
    }
  }
}'

# trunkList refuse de répondre sans cdrAuths (1646-1400) et n'accepte que des
# identités SIP complètes login@domain (INVALID_QUERY sinon).
readonly REQ_CDR='query($debut: String, $fin: String, $p: Pagination, $auths: [String]) {
  callLogs {
    trunkList(startDate: $debut, endDate: $fin, pagination: $p, cdrAuths: $auths) {
      edges { id date duration cdrAuth }
      pageInfo { count nbPage page }
    }
  }
}'

# Sans fuseau, l'API lit les bornes en UTC : une heure locale décalerait la
# fenêtre dans le futur. La borne de fin n'étant appliquée qu'au jour près, la
# fenêtre est refiltrée au balayage.
date_fin=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
date_debut=$(date -u -d "${fenetre_min} minutes ago" '+%Y-%m-%dT%H:%M:%SZ')
debut_epoch=$(date +%s)

interroger() {
    local requete="$1" variables="$2" fichier_sortie="$3"
    local fichier_corps="${fichier_sortie}.corps"
    jq -nc --arg q "$requete" --argjson v "$variables" '{query:$q, variables:$v}' > "$fichier_corps"
    curl -s --max-time "$timeout_api" --connect-timeout 5 \
        "${entetes_auth[@]}" \
        -H "Content-Type: application/json" \
        -X POST --data-binary "@${fichier_corps}" \
        "$SEWAN_URL_API" > "$fichier_sortie" 2>/dev/null
    echo $? > "${fichier_sortie}.code"
    rm -f "$fichier_corps"
}

ERREUR_GQL=""
verifier() {
    local fichier="$1" code_curl code_gql message cause
    ERREUR_GQL=""
    code_curl=$(cat "${fichier}.code" 2>/dev/null)
    [[ "$code_curl" =~ ^[0-9]+$ ]] || code_curl=1
    if (( code_curl != 0 )) || [[ ! -s "$fichier" ]]; then
        ERREUR_GQL="API Sewan injoignable (curl exit: ${code_curl} - $(traduire_erreur_curl "$code_curl"))"
        return 3
    fi
    code_gql=$(jq -r '.errors[0].extensions.code // empty' "$fichier" 2>/dev/null)
    message=$(jq -r '.errors[0].message // empty' "$fichier" 2>/dev/null)
    if [[ "$code_gql" == "UNAUTHENTICATED" || "$code_gql" == "FORBIDDEN" ]]; then
        ERREUR_GQL="Accès Sewan refusé (${code_gql}) : ${message}"
        return 3
    fi
    if [[ -n "$message" ]]; then
        # Le message des erreurs internes Sewan est générique ou réduit à un
        # horodatage : la cause réelle est dans extensions.errors.
        cause=$(jq -r '.errors[0].extensions.errors[0]?
            | .debug_message // .external.errors[0].debug_message // .title // empty' "$fichier" 2>/dev/null)
        ERREUR_GQL="Erreur GraphQL Sewan : ${cause:-$message}"
        return 1
    fi
    return 0
}

# Lance une commande en arrière-plan sans dépasser le parallélisme demandé
actifs=0
lancer() {
    "$@" &
    (( actifs++ ))
    if (( actifs >= parallelisme )); then
        wait -n
        (( actifs-- ))
    fi
}

fichier_trunks="${travail}/trunks.ndjson"
: > "$fichier_trunks"
page=1
nb_pages=1
while (( page <= nb_pages )); do
    vars=$(jq -nc --arg org "$organisation" --argjson page "$page" --argjson limit 100 \
        '{org:$org, p:{page:$page, limit:$limit}}')
    interroger "$REQ_TRUNKS" "$vars" "${travail}/trunks_${page}.json"
    if ! verifier "${travail}/trunks_${page}.json"; then
        echo "ERREUR - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi
    jq -c '(.data.trunk.listTrunks.edges // [])[]' "${travail}/trunks_${page}.json" >> "$fichier_trunks" 2>/dev/null
    nb_pages=$(jq -r '.data.trunk.listTrunks.pageInfo.nbPage // 1' "${travail}/trunks_${page}.json" 2>/dev/null)
    [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
    (( page++ ))
done
nb_trunks=$(wc -l < "$fichier_trunks")
journal "${nb_trunks} trunk(s) inventorié(s)"
if (( nb_trunks == 0 )); then
    echo "ERREUR - Aucun trunk dans l'organisation ${etiquette_org}"
    exit $STATE_UNKNOWN
fi

# ── Identités SIP des trunks, par lots d'alias ─────────────────────────────
# Un trunk porte un compte SIP propre et un compte par site raccordé : chacun peut
# apparaître comme cdrAuth dans les CDR du trunk.
fichier_ids="${travail}/ids_trunks.txt"
jq -r '.trunkId // empty' "$fichier_trunks" > "$fichier_ids"
split -l "$TAILLE_LOT" -d -a 4 "$fichier_ids" "${travail}/lot_"

fichier_identites="${travail}/identites.ndjson"
: > "$fichier_identites"
nb_lots_ko=0
for fichier_lot in "${travail}"/lot_[0-9][0-9][0-9][0-9]; do
    [[ -f "$fichier_lot" ]] || continue
    requete=$(jq -Rrn '[inputs | select(. != "")] as $ids
        | "query(" + ([range(0; $ids | length) | "$v\(.): UUID!"] | join(", ")) + ") { trunk { "
          + ([range(0; $ids | length)
              | "t\(.): getTrunkSIPAccountNames(trunkId: $v\(.)) { edges { accountName trunkSiteId } }"]
             | join(" "))
          + " } }"' "$fichier_lot")
    variables=$(jq -Rcn '[inputs | select(. != "")] as $ids
        | [range(0; $ids | length) as $r | {key: "v\($r)", value: $ids[$r]}] | from_entries' "$fichier_lot")
    interroger "$requete" "$variables" "${fichier_lot}.json"
    verifier "${fichier_lot}.json"
    code_verif=$?
    if (( code_verif == 3 )); then
        echo "ERREUR - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi
    # Un trunk introuvable n'annule pas le lot : GraphQL renvoie les autres alias.
    if ! jq -e '.data.trunk' "${fichier_lot}.json" &>/dev/null; then
        journal "lot $(basename "$fichier_lot") en échec : ${ERREUR_GQL:-réponse vide}"
        (( nb_lots_ko++ ))
        continue
    fi
    (( code_verif != 0 )) && journal "lot $(basename "$fichier_lot") partiel : ${ERREUR_GQL}"
    jq -c --rawfile liste "$fichier_lot" '
        ($liste | split("\n") | map(select(. != ""))) as $ids
        | range(0; $ids | length) as $r
        | (.data.trunk["t\($r)"].edges // [])[]
        | select((.accountName // "") != "")
        | {auth: (.accountName | ascii_downcase), trunkId: $ids[$r]}
    ' "${fichier_lot}.json" >> "$fichier_identites" 2>/dev/null
done

sort -u -o "$fichier_identites" "$fichier_identites"
nb_identites=$(wc -l < "$fichier_identites")
nb_trunks_identifies=$(jq -r '.trunkId' "$fichier_identites" | sort -u | grep -c .)
nb_trunks_sans_identite=$(( nb_trunks - nb_trunks_identifies ))
journal "${nb_identites} identité(s) SIP sur ${nb_trunks_identifies} trunk(s), ${nb_trunks_sans_identite} trunk(s) sans identité, ${nb_lots_ko} lot(s) en échec"
if (( nb_identites == 0 )); then
    echo "ERREUR - Aucune identité SIP (login@domain) lue sur les ${nb_trunks} trunk(s) : CDR de trunk inaccessibles${ERREUR_GQL:+ (${ERREUR_GQL})}"
    exit $STATE_UNKNOWN
fi

# ── Rapatriement des CDR de trunk, par groupes d'identités ─────────────────
# Les identités sont réparties en groupes : le service interne relaie cdrAuths
# en paramètres d'URL, qu'une liste de plusieurs centaines d'identités ferait déborder.
jq -r '.auth' "$fichier_identites" | sort -u | split -l "$taille_groupe" -d -a 4 - "${travail}/groupe_"
groupes=()
for fichier_groupe in "${travail}"/groupe_[0-9][0-9][0-9][0-9]; do
    [[ -f "$fichier_groupe" ]] || continue
    groupes+=("$(basename "$fichier_groupe")")
done

demander_cdr() {
    local groupe="$1" page="$2"
    local vars
    vars=$(jq -Rcn --arg debut "$date_debut" --arg fin "$date_fin" \
        --argjson page "$page" --argjson limit "$limite_page" \
        '{debut:$debut, fin:$fin, p:{page:$page, limit:$limit}, auths:[inputs | select(. != "")]}' \
        "${travail}/${groupe}")
    interroger "$REQ_CDR" "$vars" "${travail}/cdr_${groupe}_${page}.json"
}

for groupe in "${groupes[@]}"; do
    lancer demander_cdr "$groupe" 1
done
wait
actifs=0

fichier_cdr="${travail}/cdr.ndjson"
: > "$fichier_cdr"
fichier_suite="${travail}/pages_suivantes.txt"
: > "$fichier_suite"
nb_pages_ko=0
nb_groupes_ok=0
pages_prevues=0
derniere_erreur=""

for groupe in "${groupes[@]}"; do
    fichier_page="${travail}/cdr_${groupe}_1.json"
    verifier "$fichier_page"
    code_verif=$?
    if (( code_verif == 3 )); then
        echo "ERREUR - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi
    if (( code_verif != 0 )); then
        journal "${groupe} page 1 : ${ERREUR_GQL}"
        derniere_erreur="$ERREUR_GQL"
        (( nb_pages_ko++ ))
        continue
    fi
    (( nb_groupes_ok++ ))
    jq -c '(.data.callLogs.trunkList.edges // [])[]' "$fichier_page" >> "$fichier_cdr" 2>/dev/null
    nb_pages=$(jq -r '.data.callLogs.trunkList.pageInfo.nbPage // 1' "$fichier_page" 2>/dev/null)
    [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
    (( pages_prevues += nb_pages ))
    for (( page = 2; page <= nb_pages; page++ )); do
        echo "${groupe} ${page}" >> "$fichier_suite"
    done
done

# Un refus sur tous les groupes (droits, identités rejetées) ne doit pas déposer
# un instantané à zéro appel, que la sonde prendrait pour une nuit calme.
if (( nb_groupes_ok == 0 )); then
    echo "ERREUR - CDR de trunk refusés pour les ${#groupes[@]} groupe(s) d'identités : ${derniere_erreur}"
    exit $STATE_UNKNOWN
fi

tronque=0
pages_restantes=$(( max_pages - ${#groupes[@]} ))
(( pages_restantes < 0 )) && pages_restantes=0
if (( $(wc -l < "$fichier_suite") > pages_restantes )); then
    # Au-delà du plafond le pic reste un minorant : le drapeau permet aux sondes
    # de le dire plutôt que d'affirmer une occupation qu'elles n'ont pas vue.
    tronque=1
fi
journal "${#groupes[@]} groupe(s), ${pages_prevues} page(s) de CDR au total, plafond ${max_pages}"

head -n "$pages_restantes" "$fichier_suite" > "${fichier_suite}.retenues"
while read -r groupe page; do
    lancer demander_cdr "$groupe" "$page"
done < "${fichier_suite}.retenues"
wait

while read -r groupe page; do
    fichier_page="${travail}/cdr_${groupe}_${page}.json"
    verifier "$fichier_page"
    code_verif=$?
    if (( code_verif == 3 )); then
        echo "ERREUR - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi
    if (( code_verif != 0 )); then
        journal "${groupe} page ${page} : ${ERREUR_GQL}"
        (( nb_pages_ko++ ))
        continue
    fi
    jq -c '(.data.callLogs.trunkList.edges // [])[]' "$fichier_page" >> "$fichier_cdr" 2>/dev/null
done < "${fichier_suite}.retenues"

nb_appels=$(wc -l < "$fichier_cdr")
journal "${nb_appels} CDR de trunk rapatrié(s), ${nb_pages_ko} page(s) en erreur"

# ── Balayage : deux événements par appel, tri, somme courante ──────────────
# Les dates arrivent en ISO 8601 avec millisecondes, que fromdateiso8601 refuse :
# la fraction est retirée avant conversion, plutôt que d'appeler date(1) par CDR —
# vingt-cinq mille forks tiendraient plus longtemps que la fenêtre observée.
# Un cdrAuth absent de l'inventaire garde sa propre ligne, préfixée par « ? ».
fichier_evenements="${travail}/evenements.txt"
# TZ=UTC : jq 1.6 (Debian 12) décale fromdateiso8601 d'une heure en heure d'été
TZ=UTC jq -rn --slurpfile identites "$fichier_identites" --argjson debut_fenetre "$(date -d "$date_debut" +%s)" '
    def epoch:
      . as $d
      | (try ($d | sub("\\.[0-9]+"; "") | fromdateiso8601) catch null)
        // (try ($d | strptime("%Y-%m-%dT%H:%M:%S") | mktime) catch null)
        // (try ($d | strptime("%Y-%m-%d %H:%M:%S") | mktime) catch null);
    (reduce $identites[] as $e ({}; .[$e.auth] = $e.trunkId)) as $trunk_de
    | inputs
    | ((.cdrAuth // "") | ascii_downcase) as $auth
    | select($auth != "")
    | ($trunk_de[$auth] // ("?" + $auth)) as $cle
    | ((.date // "") | epoch) as $debut
    | select($debut != null and $debut >= $debut_fenetre)
    | ($debut + (if (.duration // 0) > 0 then .duration else 1 end)) as $fin
    | "\($cle)\u001f\($fin)\u001f1\u001f-1",
      "\($cle)\u001f\($debut)\u001f2\u001f1"
' "$fichier_cdr" 2>/dev/null > "$fichier_evenements"

# Le tri ordonne par trunk puis par instant ; à instant égal les fins (rang 1)
# passent avant les débuts (rang 2), pour ne pas compter comme simultanés deux
# appels dont l'un s'achève exactement quand l'autre commence.
fichier_pics="${travail}/pics.txt"
sort -t $'\x1f' -k1,1 -k2,2n -k3,3n "$fichier_evenements" \
  | awk -F '\x1f' -v OFS='\x1f' '
    function vider() {
        if (cle != "") print cle, pic, appels, instant_pic
    }
    {
        if ($1 != cle) { vider(); cle = $1; courant = 0; pic = 0; appels = 0; instant_pic = 0 }
        courant += $4
        if ($4 < 0) appels++
        if (courant > pic) { pic = courant; instant_pic = $2 }
    }
    END { vider() }' > "$fichier_pics"

fin_epoch=$(date +%s)
fichier_cache="${rep_cache}/canaux.json"
fichier_tmp="${fichier_cache}.tmp$$"

# trunkNumber reste l'étiquette secondaire lue et filtrée par check_sewan_trunk_canaux :
# PAI du trunk, à défaut son nom, et l'identité SIP brute pour un cdrAuth non rattaché.
jq -n \
    --arg date "$(date '+%Y-%m-%d %H:%M:%S')" \
    --arg debut "$date_debut" \
    --arg fin "$date_fin" \
    --argjson epoch "$fin_epoch" \
    --argjson duree "$(( fin_epoch - debut_epoch ))" \
    --argjson fenetre "$fenetre_min" \
    --argjson appels "$nb_appels" \
    --argjson tronque "$tronque" \
    --argjson pages_ko "$nb_pages_ko" \
    --argjson identites "$nb_identites" \
    --argjson sans_identite "$nb_trunks_sans_identite" \
    --slurpfile trunks "$fichier_trunks" \
    --rawfile pics "$fichier_pics" '
    ( $trunks
      | map({ id: (.trunkId // ""), nom: (.name // ""), pai: (.pai // ""),
              canaux: (.channels // 0), statut: (.status // "") }) ) as $inventaire
    | ( reduce $inventaire[] as $t ({}; .[$t.id] = $t) ) as $par_id
    | ( $pics | split("\n") | map(select(. != "") | split("\u001f")
          | { cle: .[0], pic: (.[1] | tonumber), appels: (.[2] | tonumber),
              instant_pic: (.[3] | tonumber) }) ) as $mesures
    | {
        collecte: { date: $date, epoch: $epoch, duree: $duree, fenetre_min: $fenetre,
                    debut: $debut, fin: $fin, cdr_lus: $appels,
                    tronque: ($tronque == 1), pages_en_erreur: $pages_ko,
                    identites_sip: $identites, trunks_sans_identite: $sans_identite },
        trunks: [ $mesures[]
          | . as $m
          | $par_id[$m.cle] as $t
          | { trunkNumber: (if $t == null then ($m.cle | ltrimstr("?"))
                            elif $t.pai != "" then $t.pai
                            else $t.nom end),
              pic: $m.pic,
              appels: $m.appels,
              instant_pic: $m.instant_pic,
              trunk: ($t.nom // null),
              trunk_id: ($t.id // null),
              statut: ($t.statut // null),
              canaux: ($t.canaux // null),
              occupation: (if ($t.canaux // 0) > 0
                           then (($m.pic * 100) / $t.canaux)
                           else null end) } ],
        inventaire: { trunks: ($inventaire | length),
                      canaux: ([ $inventaire[] | .canaux ] | add // 0),
                      sans_trafic: ([ $inventaire[]
                                      | select(.statut == "ACTIVE")
                                      | . as $t
                                      | select([ $mesures[] | select(.cle == $t.id) ] | length == 0)
                                    ] | length) }
      }' > "$fichier_tmp" 2>/dev/null

if [[ ! -s "$fichier_tmp" ]]; then
    rm -f "$fichier_tmp"
    echo "ERREUR - Agrégation des canaux impossible (réponse API inattendue)"
    exit $STATE_UNKNOWN
fi
mv -f "$fichier_tmp" "$fichier_cache"

nb_trunks_vus=$(jq -r '.trunks | length' "$fichier_cache" 2>/dev/null)
echo "OK - ${nb_appels} CDR de trunk balayé(s) sur ${fenetre_min} min, ${nb_trunks_vus} trunk(s) avec trafic, ${nb_identites} identité(s) SIP, ${nb_trunks_sans_identite} trunk(s) sans identité en $(( fin_epoch - debut_epoch ))s -> ${fichier_cache}"
exit $STATE_OK
