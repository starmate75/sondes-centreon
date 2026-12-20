#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : collecte_sewan_organisation.sh
# Description : Collecteur des données d'organisation Sewan qui évoluent lentement :
#               sites, identités, annuaire et lignes mobiles. Sur un revendeur, les
#               trois premières ne se lisent que filiale par filiale — 271 organisations
#               chez le client — et les lignes mobiles demandent une vingtaine de pages.
#               Interrogées à chaque contrôle, check_sewan_organisation_annuaire dépassait les 60 s
#               au bout desquels le moteur Centreon coupe un check (65 à 69 s mesurés le
#               2026-09-12), check_sewan_mobile et check_sewan_organisation_identites en approchaient.
#               Ce collecteur passe une fois par heure et dépose un instantané que
#               check_sewan_organisation_sites, check_sewan_organisation_identites, check_sewan_organisation_annuaire et
#               check_sewan_mobile lisent sans toucher à l'API.
#               Les domaines restent interrogés par requêtes séparées : un champ racine
#               non nullable en erreur annulerait toute la réponse d'une requête mixte.
# Date        : 2026-09-12
# Version     : 1.1
# Usage       : ./collecte_sewan_organisation.sh [-o <organizationId>] [-C <conf>] [-d <rep>] [-P <n>] [-t <sec>] [-v]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Collecte de l'organisation déclarée dans le fichier de credentials :
#   ./collecte_sewan_organisation.sh
#
#   --- Planification : crontab de centreon-engine, éditée depuis root ---
#   crontab -u centreon-engine -e
#   7 * * * * /usr/lib/centreon/plugins/collecte_sewan_organisation.sh -P 8 -C /etc/centreon/sewan_credentials.conf -d /var/lib/centreon/sewan 2>&1 | logger -t collecte_sewan_organisation
# =============================================================================

set -uo pipefail
IFS=$'\n\t'

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly TIMEOUT_DEFAUT=60
# Monter le parallélisme ralentit Sewan : annuaire en 64 s à -P 16, 76 s à -P 24.
readonly PARALLELISME_DEFAUT=8
readonly PLAFOND_PAGES_IDENTITES=20
readonly PLAFOND_PAGES_MOBILE=50
readonly STATE_OK=0
readonly STATE_UNKNOWN=3

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-d <rep>] [-P <n>] [-t <sec>] [-v]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -d  Répertoire du cache (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -P  Organisations interrogées en parallèle (défaut: ${PARALLELISME_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -v  Mode verbeux"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Sortie : <rep>/<organizationId>_organisation.json"
    exit 0
}

# Traduit un code de sortie curl en message explicite (voir man curl, EXIT CODES)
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
organisation=""
rep_cache="$REP_CACHE_DEFAUT"
timeout_api="$TIMEOUT_DEFAUT"
parallelisme="$PARALLELISME_DEFAUT"
verbeux=0

while getopts "o:C:d:P:t:vh" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        d) rep_cache="${OPTARG%/}" ;;
        P) parallelisme="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        v) verbeux=1 ;;
        h) afficher_aide ;;
        *) echo "ERREUR - Option invalide : -${OPTARG:-?}"; exit $STATE_UNKNOWN ;;
    esac
done

# Trace horodatée, seulement en mode verbeux
journal() { (( verbeux == 1 )) && echo "[$(date '+%H:%M:%S')] $*"; return 0; }

if [[ ! "$parallelisme" =~ ^[0-9]+$ ]] || (( parallelisme < 1 )); then
    echo "ERREUR - Réglage invalide : parallelisme=${parallelisme}"
    exit $STATE_UNKNOWN
fi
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
[[ -z "${SEWAN_URL_API:-}" ]] && SEWAN_URL_API="https://sophia3.sewan.fr/go/api/graphql/partners"
[[ -z "${SEWAN_ENTETE_AUTH:-}" ]] && SEWAN_ENTETE_AUTH="Authorization: Bearer"

entetes_auth=()
[[ -n "${SEWAN_TOKEN:-}"  ]] && entetes_auth+=(-H "${SEWAN_ENTETE_AUTH} ${SEWAN_TOKEN}")
[[ -n "${SEWAN_COOKIE:-}" ]] && entetes_auth+=(-H "Cookie: ${SEWAN_COOKIE}")

mkdir -p "$rep_cache" 2>/dev/null || {
    echo "ERREUR - Répertoire de cache non créable : ${rep_cache}"
    exit $STATE_UNKNOWN
}

# Une collecte dure environ deux minutes ; si Sewan ralentit au point de dépasser
# l'heure, la suivante ne doit pas doubler la charge sur l'API.
exec 9>"${rep_cache}/.collecte_organisation.verrou"
if ! flock -n 9; then
    echo "OK - Collecte précédente encore en cours, passage ignoré"
    exit $STATE_OK
fi

travail=$(mktemp -d "${TMPDIR:-/tmp}/sewan_organisation.XXXXXX") || {
    echo "ERREUR - Répertoire de travail non créable"
    exit $STATE_UNKNOWN
}
trap 'rm -rf "$travail"' EXIT

# Exécute une requête GraphQL. Le résultat est déposé dans REPONSE_GQL et le
# message d'erreur éventuel dans ERREUR_GQL.
# Retour : 0 succès, 3 erreur fatale (réseau, accès refusé), 1 erreur métier.
REPONSE_GQL=""
ERREUR_GQL=""
appel_graphql() {
    local requete="$1" variables="${2:-null}"
    local corps reponse curl_exit code_gql erreur_gql essai
    REPONSE_GQL=""
    ERREUR_GQL=""
    corps=$(jq -nc --arg q "$requete" --argjson v "$variables" '{query:$q, variables:$v}') || {
        ERREUR_GQL="Construction de la requête GraphQL impossible"
        return 3
    }
    # Une seconde tentative sur échec réseau : une page mobile expirée sur dix-huit
    # suffisait à enregistrer l'erreur dans l'instantané, et check_sewan_mobile restait
    # en UNKNOWN jusqu'à la collecte suivante, une heure plus tard (2026-09-25).
    for essai in 1 2; do
        reponse=$(printf '%s' "$corps" | curl -s --max-time "$timeout_api" --connect-timeout 5 \
            "${entetes_auth[@]}" \
            -H "Content-Type: application/json" \
            -X POST --data-binary @- \
            "$SEWAN_URL_API" 2>/dev/null)
        curl_exit=$?
        [[ $curl_exit -eq 0 && -n "$reponse" ]] && break
        (( essai == 1 )) && sleep 5
    done
    if [[ $curl_exit -ne 0 || -z "$reponse" ]]; then
        ERREUR_GQL="API Sewan injoignable (curl exit: ${curl_exit} - $(traduire_erreur_curl "$curl_exit"))"
        return 3
    fi
    code_gql=$(echo "$reponse" | jq -r '.errors[0].extensions.code // empty' 2>/dev/null)
    erreur_gql=$(echo "$reponse" | jq -r '.errors[0].message // empty' 2>/dev/null)
    if [[ "$code_gql" == "UNAUTHENTICATED" || "$code_gql" == "FORBIDDEN" ]]; then
        ERREUR_GQL="Accès Sewan refusé (${code_gql}) : ${erreur_gql} — jeton/session expiré"
        return 3
    fi
    if [[ -n "$erreur_gql" ]]; then
        ERREUR_GQL="Erreur GraphQL Sewan : ${erreur_gql}"
        return 1
    fi
    REPONSE_GQL="$reponse"
    return 0
}

# count est demandé partout même sans servir : getMobileLines rend nbPage à null quand
# count est absent, et la pagination s'arrête alors à la première page sans la moindre
# erreur (100 lignes mobiles sur 1 784 le 2026-09-12). Rien ne garantit que les autres
# résolveurs ne partagent pas ce comportement.
readonly REQ_FILIALES='query($id: ID!, $p: Pagination) {
  organization {
    getOrganizations(parentOrganizationId: $id, pagination: $p) {
      edges { id }
      pageInfo { count nbPage }
    }
  }
}'
readonly REQ_SITES='query($org: ID!, $p: Pagination) {
  site {
    getSites(organizationId: $org, pagination: $p) {
      edges { id name identityCount }
      pageInfo { count nbPage }
    }
  }
}'
readonly REQ_IDENTITES='query($org: ID, $p: Pagination) {
  identity {
    getIdentities(organizationId: $org, pagination: $p) {
      edges { id displayName email type createdAt site { name } }
      pageInfo { count nbPage }
    }
  }
}'
readonly REQ_ANNUAIRE='query($org: UUID!, $p: Pagination) {
  phoneBook {
    stats(organizationId: $org) { personal internal external total }
    list(organizationId: $org, pagination: $p) {
      edges { email phoneNumbers { phoneNumber } }
      pageInfo { count nbPage }
    }
  }
}'
readonly REQ_MOBILE='query($owner: OwnerInput!, $p: Pagination, $recursif: Boolean) {
  mobileTelephony {
    getMobileLines(owner: $owner, pagination: $p, recursive: $recursif) {
      edges { id number status phoneNumberStatus activationError }
      pageInfo { count nbPage }
    }
  }
}'

debut_epoch=$(date +%s)

# ── Organisations couvertes : la racine et ses sous-organisations ──────────
# L'API ne remonte pas sites, identités ni annuaire des filiales sur leur racine :
# sur un revendeur la racine renvoie zéro et tout le parc est porté par les filiales.
echo "$organisation" > "${travail}/organisations.txt"
page=1
nb_pages=1
while (( page <= nb_pages )); do
    vars=$(jq -nc --arg id "$organisation" --argjson page "$page" '{id:$id, p:{page:$page, limit:100}}')
    if ! appel_graphql "$REQ_FILIALES" "$vars"; then
        echo "ERREUR - Liste des filiales illisible : ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi
    echo "$REPONSE_GQL" | jq -r '.data.organization.getOrganizations.edges[]?.id // empty' >> "${travail}/organisations.txt"
    nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.organization.getOrganizations.pageInfo.nbPage // 1' 2>/dev/null)
    [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
    (( page++ ))
done
nb_organisations=$(grep -c . "${travail}/organisations.txt")
journal "${nb_organisations} organisation(s) à parcourir"

# Relève les sites d'une organisation ; un échec est consigné sans interrompre les autres
collecter_sites() {
    local org="$1" rang="$2" page=1 nb_pages=1 vars
    while (( page <= nb_pages )); do
        vars=$(jq -nc --arg org "$org" --argjson page "$page" '{org:$org, p:{page:$page, limit:100}}')
        if ! appel_graphql "$REQ_SITES" "$vars"; then
            echo "$ERREUR_GQL" > "${travail}/sites_erreur_${rang}"
            return
        fi
        echo "$REPONSE_GQL" | jq -c '.data.site.getSites.edges[]?' >> "${travail}/sites_${rang}.ndjson" 2>/dev/null
        nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.site.getSites.pageInfo.nbPage // 1' 2>/dev/null)
        [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
        (( page++ ))
    done
}

# Relève les identités d'une organisation et le total déclaré par l'API
collecter_identites() {
    local org="$1" rang="$2" page=1 nb_pages=1 vars
    while (( page <= nb_pages && page <= PLAFOND_PAGES_IDENTITES )); do
        vars=$(jq -nc --arg org "$org" --argjson page "$page" '{org:$org, p:{page:$page, limit:500}}')
        if ! appel_graphql "$REQ_IDENTITES" "$vars"; then
            echo "$ERREUR_GQL" > "${travail}/identites_erreur_${rang}"
            return
        fi
        (( page == 1 )) && echo "$REPONSE_GQL" | jq -r '.data.identity.getIdentities.pageInfo.count // 0' > "${travail}/identites_compte_${rang}" 2>/dev/null
        echo "$REPONSE_GQL" | jq -c '(.data.identity.getIdentities.edges // [])[]' >> "${travail}/identites_${rang}.ndjson" 2>/dev/null
        nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.identity.getIdentities.pageInfo.nbPage // 1' 2>/dev/null)
        [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
        (( page++ ))
    done
}

# Relève les compteurs d'annuaire d'une organisation : total, internes, externes,
# personnels, fiches sans numéro, fiches sans courriel
collecter_annuaire() {
    local org="$1" rang="$2" page=1 nb_pages=1 vars compteurs="" n c sans_numero=0 sans_courriel=0
    while (( page <= nb_pages )); do
        vars=$(jq -nc --arg org "$org" --argjson page "$page" '{org:$org, p:{page:$page, limit:500}}')
        if ! appel_graphql "$REQ_ANNUAIRE" "$vars"; then
            echo "$ERREUR_GQL" > "${travail}/annuaire_erreur_${rang}"
            return
        fi
        (( page == 1 )) && compteurs=$(echo "$REPONSE_GQL" | jq -c '
            .data.phoneBook.stats | [ (.total // 0), (.internal // 0), (.external // 0), (.personal // 0) ]' 2>/dev/null)
        n=$(echo "$REPONSE_GQL" | jq -r '[ .data.phoneBook.list.edges[]? | select((.phoneNumbers // []) | length == 0) ] | length' 2>/dev/null)
        c=$(echo "$REPONSE_GQL" | jq -r '[ .data.phoneBook.list.edges[]? | select((.email // "") == "") ] | length' 2>/dev/null)
        [[ "$n" =~ ^[0-9]+$ ]] || n=0
        [[ "$c" =~ ^[0-9]+$ ]] || c=0
        sans_numero=$(( sans_numero + n ))
        sans_courriel=$(( sans_courriel + c ))
        nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.phoneBook.list.pageInfo.nbPage // 1' 2>/dev/null)
        [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
        (( page++ ))
    done
    jq -nc --argjson base "${compteurs:-[0,0,0,0]}" --argjson n "$sans_numero" --argjson c "$sans_courriel" \
        '$base + [$n, $c]' > "${travail}/annuaire_${rang}.ndjson"
}

# Lance une fonction de collecte sur toutes les organisations, en parallèle borné
lancer_phase() {
    local fonction="$1" actifs=0 rang=0 org
    while read -r org; do
        "$fonction" "$org" "$rang" &
        (( actifs++ ))
        if (( actifs >= parallelisme )); then
            wait -n
            (( actifs-- ))
        fi
        (( rang++ ))
    done < "${travail}/organisations.txt"
    wait
}

for phase in sites identites annuaire; do
    journal "phase ${phase}"
    lancer_phase "collecter_${phase}"
done

# ── Lignes mobiles : récursives depuis la racine, pas de parcours des filiales ─
journal "phase mobile"
erreur_mobile=""
tronque_mobile=0
: > "${travail}/mobile.ndjson"
proprietaire=$(jq -nc --arg id "$organisation" '{id:$id, type:"organization"}')
page=1
nb_pages=1
while (( page <= nb_pages )); do
    if (( page > PLAFOND_PAGES_MOBILE )); then
        tronque_mobile=1
        break
    fi
    vars=$(jq -nc --argjson owner "$proprietaire" --argjson page "$page" \
        '{owner:$owner, p:{page:$page, limit:100}, recursif: true}')
    if ! appel_graphql "$REQ_MOBILE" "$vars"; then
        erreur_mobile="$ERREUR_GQL"
        break
    fi
    echo "$REPONSE_GQL" | jq -c '.data.mobileTelephony.getMobileLines.edges[]?' >> "${travail}/mobile.ndjson" 2>/dev/null
    nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.mobileTelephony.getMobileLines.pageInfo.nbPage // 1' 2>/dev/null)
    [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
    (( page++ ))
done

# ── Écriture de l'instantané ───────────────────────────────────────────────
# Tout transite par des fichiers : accumuler ce JSON en argument de jq dépasserait
# la taille maximale d'un argument (128 Ko) sur un parc important.
for type in sites identites annuaire; do
    cat "${travail}"/${type}_[0-9]*.ndjson > "${travail}/${type}.ndjson" 2>/dev/null || : > "${travail}/${type}.ndjson"
    find "$travail" -maxdepth 1 -name "${type}_erreur_*" | wc -l > "${travail}/${type}.nb_erreurs"
    premiere=$(find "$travail" -maxdepth 1 -name "${type}_erreur_*" -print -quit)
    if [[ -n "$premiere" ]]; then cat "$premiere" > "${travail}/${type}.message"; else : > "${travail}/${type}.message"; fi
done
identites_declarees=$(cat "${travail}"/identites_compte_* 2>/dev/null | awk '{ s += $1 } END { print s + 0 }')

fin_epoch=$(date +%s)
fichier_cache="${rep_cache}/${organisation}_organisation.json"
fichier_tmp="${fichier_cache}.tmp$$"

jq -n \
    --arg org "$organisation" \
    --arg date "$(date '+%Y-%m-%d %H:%M:%S')" \
    --argjson epoch "$fin_epoch" \
    --argjson duree "$(( fin_epoch - debut_epoch ))" \
    --argjson organisations "$nb_organisations" \
    --argjson declarees "$identites_declarees" \
    --argjson err_sites "$(cat "${travail}/sites.nb_erreurs")" \
    --argjson err_identites "$(cat "${travail}/identites.nb_erreurs")" \
    --argjson err_annuaire "$(cat "${travail}/annuaire.nb_erreurs")" \
    --rawfile msg_sites "${travail}/sites.message" \
    --rawfile msg_identites "${travail}/identites.message" \
    --rawfile msg_annuaire "${travail}/annuaire.message" \
    --arg erreur_mobile "$erreur_mobile" \
    --argjson tronque_mobile "$tronque_mobile" \
    --slurpfile sites "${travail}/sites.ndjson" \
    --slurpfile identites "${travail}/identites.ndjson" \
    --slurpfile annuaire "${travail}/annuaire.ndjson" \
    --slurpfile mobile "${travail}/mobile.ndjson" '
    {
      collecte: { organisation: $org, date: $date, epoch: $epoch, duree: $duree, organisations: $organisations },
      sites:     { erreurs: $err_sites, message: ($msg_sites | rtrimstr("\n")), lignes: $sites },
      identites: { erreurs: $err_identites, message: ($msg_identites | rtrimstr("\n")), declarees: $declarees, lignes: $identites },
      annuaire:  { erreurs: $err_annuaire, message: ($msg_annuaire | rtrimstr("\n")), organisations: $annuaire },
      mobile:    { erreur: $erreur_mobile, tronque: ($tronque_mobile == 1), lignes: $mobile }
    }' > "$fichier_tmp" 2>/dev/null

if [[ ! -s "$fichier_tmp" ]]; then
    rm -f "$fichier_tmp"
    echo "ERREUR - Écriture du cache impossible : ${fichier_cache}"
    exit $STATE_UNKNOWN
fi

# Remplacement atomique : une sonde qui lit pendant la collecte ne voit jamais de fichier tronqué
mv -f "$fichier_tmp" "$fichier_cache"
chmod 644 "$fichier_cache" 2>/dev/null

resume=$(jq -r '"\(.sites.lignes | length) site(s), \(.identites.lignes | length) identité(s), \(.annuaire.organisations | length) annuaire(s), \(.mobile.lignes | length) ligne(s) mobile(s)"' "$fichier_cache")
erreurs=$(jq -r '[ (if .sites.erreurs > 0 then "sites: \(.sites.erreurs)" else empty end),
                   (if .identites.erreurs > 0 then "identités: \(.identites.erreurs)" else empty end),
                   (if .annuaire.erreurs > 0 then "annuaire: \(.annuaire.erreurs)" else empty end),
                   (if .mobile.erreur != "" then "mobile: \(.mobile.erreur)" else empty end) ] | join(", ")' "$fichier_cache")
echo "OK - ${nb_organisations} organisation(s) : ${resume} en $(( fin_epoch - debut_epoch ))s -> ${fichier_cache}${erreurs:+ (erreurs ${erreurs})}"
exit $STATE_OK
