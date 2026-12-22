#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_postes_bornes_dect.sh
# Description : Bornes DECT maîtres des sites Sewan (Gigaset N870 IP PRO, N610 IP
#               PRO, Yealink W70B…) : en service ou HS. Une borne maître porte les
#               enregistrements SIP de tous ses combinés et signe chacun d'eux de
#               son adresse MAC (agent « Gigaset N870 IP PRO/…;589EC6A7CBF3 ») :
#               quand elle tombe, tous ces enregistrements disparaissent ensemble.
#               La liste attendue vient du stock Sewan (MAC, modèle, site) ; une
#               borne est jugée HS quand son site a des comptes DECT mais qu'aucun
#               enregistrement ne porte sa MAC. Les satellites (N870 Satellite)
#               n'ont aucun enregistrement propre : ils sont dénombrés, pas
#               supervisés. Une borne d'un site sans compte DECT est en stock ou
#               déposée, pas en panne. Lit l'instantané de collecte_sewan_endpoints.sh
#               et interroge le stock (une à deux requêtes).
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_sewan_postes_bornes_dect.sh [-o <organizationId>] [-C <conf>] [-d <rep>] [-F <min>] [-m <motif>] [-S <motif>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Bornes DECT maîtres de l'organisation par défaut :
#   ./check_sewan_postes_bornes_dect.sh
#
#   Parc de bases Spectralink dont les relais sont nommés « Repeater » :
#   ./check_sewan_postes_bornes_dect.sh -m 'Spectralink|DECT' -S 'Repeater'
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_postes_bornes_dect.sh -C /etc/centreon/sewan_credentials.conf -d /var/lib/centreon/sewan
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly FRAICHEUR_DEFAUT=30
readonly TIMEOUT_DEFAUT=25
readonly LIMITE_PAGE=1000
readonly MAX_DETAIL=15
readonly STATE_OK=0
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3
# Même motif que check_sewan_postes_dect.sh : il reconnaît un combiné DECT à son modèle.
readonly MOTIF_DECT_DEFAUT="DECT|\\bW[0-9]{2,3}[A-Z]?\\b|Gigaset|Spectralink"
readonly MOTIF_SATELLITE_DEFAUT="Satellite|Repeater|Répéteur|Relais"

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-d <rep>] [-F <min>] [-m <motif>] [-S <motif>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -d  Répertoire de l'instantané de collecte_sewan_endpoints.sh (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -F  Âge max de l'instantané en minutes (défaut: ${FRAICHEUR_DEFAUT})"
    echo "  -m  Motif (regex) identifiant un combiné DECT sur un compte (défaut: ${MOTIF_DECT_DEFAUT})"
    echo "  -S  Motif (regex) identifiant une borne satellite dans le stock (défaut: ${MOTIF_SATELLITE_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Toutes les bornes maîtres des sites équipés sont en service"
    echo "  2 = CRITICAL Au moins une borne maître HS"
    echo "  3 = UNKNOWN  Instantané absent, périmé ou incomplet, stock inaccessible"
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
fraicheur_max="$FRAICHEUR_DEFAUT"
timeout_api="$TIMEOUT_DEFAUT"
motif_dect="$MOTIF_DECT_DEFAUT"
motif_satellite="$MOTIF_SATELLITE_DEFAUT"

while getopts "o:C:d:F:m:S:t:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        d) rep_cache="${OPTARG%/}" ;;
        F) fraicheur_max="$OPTARG" ;;
        m) motif_dect="$OPTARG" ;;
        S) motif_satellite="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Chargement des accès ───────────────────────────────────────────────────
if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - la commande jq est requise mais absente sur ce poller"
    exit $STATE_UNKNOWN
fi
if [[ ! -r "$fichier_conf" ]]; then
    echo "UNKNOWN - Fichier de credentials illisible : ${fichier_conf}"
    exit $STATE_UNKNOWN
fi
# shellcheck source=/dev/null
source "$fichier_conf" 2>/dev/null || {
    echo "UNKNOWN - Fichier de credentials non exploitable : ${fichier_conf}"
    exit $STATE_UNKNOWN
}
if [[ -z "${SEWAN_TOKEN:-}" && -z "${SEWAN_COOKIE:-}" ]]; then
    echo "UNKNOWN - Aucun accès renseigné dans ${fichier_conf} (SEWAN_TOKEN ou SEWAN_COOKIE)"
    exit $STATE_UNKNOWN
fi
[[ -z "$organisation" ]] && organisation="${SEWAN_ORGANISATION_ID:-}"
if [[ -z "$organisation" ]]; then
    echo "UNKNOWN - Organisation Sewan non précisée (-o ou SEWAN_ORGANISATION_ID)"
    exit $STATE_UNKNOWN
fi
[[ -z "${SEWAN_URL_API:-}" ]] && SEWAN_URL_API="https://sophia3.sewan.fr/go/api/graphql/partners"
[[ -z "${SEWAN_ENTETE_AUTH:-}" ]] && SEWAN_ENTETE_AUTH="Authorization: Bearer"

entetes_auth=()
[[ -n "${SEWAN_TOKEN:-}"  ]] && entetes_auth+=(-H "${SEWAN_ENTETE_AUTH} ${SEWAN_TOKEN}")
[[ -n "${SEWAN_COOKIE:-}" ]] && entetes_auth+=(-H "Cookie: ${SEWAN_COOKIE}")

# ── Instantané des comptes et de leurs enregistrements ─────────────────────
fichier_cache="${rep_cache}/${organisation}.json"
if [[ ! -r "$fichier_cache" ]]; then
    echo "UNKNOWN - Instantané absent : ${fichier_cache} — lancer collecte_sewan_endpoints.sh -o ${organisation}"
    exit $STATE_UNKNOWN
fi
if ! jq -e '.collecte.epoch' "$fichier_cache" &>/dev/null; then
    echo "UNKNOWN - Instantané illisible ou incomplet : ${fichier_cache}"
    exit $STATE_UNKNOWN
fi
epoch_collecte=$(jq -r '.collecte.epoch' "$fichier_cache")
age_min=$(( ( $(date +%s) - epoch_collecte ) / 60 ))
if (( age_min > fraicheur_max )); then
    echo "UNKNOWN - Instantané périmé : ${age_min} min (max ${fraicheur_max}) — le collecteur ne tourne plus ?"
    exit $STATE_UNKNOWN
fi

# Exécute une requête GraphQL. Le résultat est déposé dans REPONSE_GQL et le
# message d'erreur éventuel dans ERREUR_GQL : passer par des variables plutôt
# que par stdout évite la substitution de commande, dont le sous-shell
# empêcherait toute sortie UNKNOWN d'interrompre la sonde.
REPONSE_GQL=""
ERREUR_GQL=""
appel_graphql() {
    local requete="$1" variables="${2:-null}"
    local corps reponse curl_exit code_gql erreur_gql cause

    REPONSE_GQL=""
    ERREUR_GQL=""
    corps=$(jq -nc --arg q "$requete" --argjson v "$variables" '{query:$q, variables:$v}') || {
        ERREUR_GQL="Construction de la requête GraphQL impossible"
        return 3
    }
    # Seconde tentative si le budget le permet : Centreon tue une sonde au bout de
    # 60 s, et l'API Sewan a des lenteurs isolées (timeouts du 2026-09-25).
    local essai
    for essai in 1 2; do
        # Budget commun à tous les appels : les pages s'additionnent, Centreon coupe à 60 s
        if (( SECONDS >= 52 )); then
            ERREUR_GQL="Délai de 52 s épuisé avant la fin de la lecture (API lente ou trop de pages)"
            return 3
        fi
        reponse=$(printf '%s' "$corps" | curl -s --max-time $(( SECONDS + timeout_api > 54 ? 54 - SECONDS : timeout_api )) --connect-timeout 5 \
            "${entetes_auth[@]}" \
            -H "Content-Type: application/json" \
            -X POST --data-binary @- \
            "$SEWAN_URL_API" 2>/dev/null)
        curl_exit=$?
        [[ $curl_exit -eq 0 && -n "$reponse" ]] && break
        (( SECONDS + timeout_api + 3 < 55 )) || break
        sleep 3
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
        # Le message des erreurs internes Sewan est générique : la cause est dans extensions.errors.
        cause=$(echo "$reponse" | jq -r '.errors[0].extensions.errors[0]?
            | .debug_message // .external.errors[0].debug_message // .title // empty' 2>/dev/null)
        ERREUR_GQL="Erreur GraphQL Sewan : ${cause:-$erreur_gql}"
        return 1
    fi
    REPONSE_GQL="$reponse"
    return 0
}

# ── Bornes déclarées dans le stock ─────────────────────────────────────────
# Le statut du stock est logistique (« inactive » pour une borne en service) : il
# ne sert pas à juger l'état, seuls MAC, modèle et site sont retenus.
readonly REQ_BORNES='query($org: UUID!, $types: [String], $p: Pagination) {
  stockResource {
    listStockResources(organizationId: $org, resourceType: $types, pagination: $p) {
      edges {
        identifier siteId
        hierarchy { name }
        meta { fields { ... on ResourceMetaString { field valeur: value } } }
      }
      pageInfo { nbPage }
    }
  }
}'

travail=$(mktemp -d "${TMPDIR:-/tmp}/sewan_bornes.XXXXXX") || { echo "UNKNOWN - Répertoire de travail non créable"; exit $STATE_UNKNOWN; }
trap 'rm -rf "$travail"' EXIT
fichier_stock="${travail}/bornes.ndjson"
: > "$fichier_stock"

page=1
nb_pages=1
while (( page <= nb_pages )); do
    vars=$(jq -nc --arg org "$organisation" --argjson page "$page" --argjson limit "$LIMITE_PAGE" \
        '{org:$org, types:["dectStation"], p:{page:$page, limit:$limit}}')
    if ! appel_graphql "$REQ_BORNES" "$vars"; then
        echo "UNKNOWN - Stock des bornes inaccessible : ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi
    echo "$REPONSE_GQL" | jq -c '.data.stockResource.listStockResources.edges[]?' >> "$fichier_stock" 2>/dev/null
    nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.stockResource.listStockResources.pageInfo.nbPage // 1' 2>/dev/null)
    [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
    (( page++ ))
done

# ── Rapprochement bornes / enregistrements ─────────────────────────────────
# Une borne sans MAC dans son agent SIP (Yealink W70B) est reconnue au dernier mot
# de son modèle dans les agents des comptes de son site. capture ne rend rien, pas
# null, quand l'agent ne porte pas de MAC : le résultat est ramené à null par un tableau.
# Sortie par borne maître : état, modèle, MAC, site, comptes DECT du site,
# enregistrements portant la borne, satellites du site, comptes non collectés.
lignes=$(jq -rn --arg sep $'\x1f' --arg motif_dect "$motif_dect" --arg motif_sat "$motif_satellite" \
    --slurpfile instantane "$fichier_cache" '
    def mac_agent: ([capture(";(?<m>[0-9A-Fa-f]{12})\\s*$") | .m | ascii_upcase] | .[0]);
    def materiel: ((.detail.appareils // []) + (.devices // []))
        | map((.model // .deviceModel // "") + " " + (.deviceType // "")) | join(" ");
    ($instantane[0].comptes // []) as $comptes
    | [ inputs
        | { mac: ((.identifier // "") | ascii_upcase | gsub("[^0-9A-F]"; "")),
            identifiant: (.identifier // "?"),
            modele: ([.meta[]? | .fields[]? | select(.field == "model") | .valeur] | first // "modèle inconnu"),
            site_id: (.siteId // ""),
            site: ((.hierarchy // []) | last | .name // "site inconnu") } ] as $bornes
    | [ $bornes[] | select(.modele | test($motif_sat; "i")) ] as $satellites
    | $bornes[]
    | select(.modele | test($motif_sat; "i") | not)
    | . as $b
    | [ $comptes[] | select(.siteId == $b.site_id and .isActive != false) ] as $comptes_site
    | [ $comptes_site[] | select(.detail.non_collecte != true) | select(materiel | test($motif_dect; "i")) ] as $comptes_dect
    | ($b.modele | split(" ") | last) as $jeton
    | ([ $comptes_site[] | .detail.endpoints[]? | (.userAgent // "") as $agent | ($agent | mac_agent) as $m
         | select(($m != null and $m == $b.mac)
                  or ($m == null and ($agent | test("\\b" + $jeton + "\\b"; "i")))) ] | length) as $vus
    | ([ $comptes_site[] | select(.detail.non_collecte == true) ] | length) as $non_collectes
    | ([ $satellites[] | select(.site_id == $b.site_id) ] | length) as $nb_sat
    | (if ($comptes_dect | length) == 0 and $non_collectes == 0 then "non_raccordee"
       elif $vus > 0 then "en_service"
       elif $non_collectes > 0 then "indeterminee"
       else "hs" end) as $etat
    | [ $etat, $b.modele, $b.identifiant, $b.site, ($comptes_dect | length), $vus, $nb_sat, $non_collectes ]
    | map(tostring) | join($sep)' "$fichier_stock" 2>/dev/null)

nb_satellites_total=$(jq -rn --arg motif_sat "$motif_satellite" \
    '[ inputs | select(([.meta[]? | .fields[]? | select(.field == "model") | .valeur] | first // "") | test($motif_sat; "i")) ] | length' \
    "$fichier_stock" 2>/dev/null)
[[ "$nb_satellites_total" =~ ^[0-9]+$ ]] || nb_satellites_total=0

nb_maitres=0; nb_service=0; nb_hs=0; nb_indeterminees=0; nb_non_raccordees=0
comptes_enregistres=0; combines_touches=0
detail_hs=""; nb_aff=0; long_output=""

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r etat modele identifiant site comptes_dect vus satellites non_collectes; do
    [[ -z "$etat" ]] && continue
    case "$etat" in
        non_raccordee)
            (( nb_non_raccordees++ ))
            long_output+="  - ${site} : ${modele} ${identifiant}, aucun compte DECT sur le site (en stock ou déposée)"$'\n'
            continue ;;
        en_service)
            (( nb_maitres++ )); (( nb_service++ ))
            comptes_enregistres=$(( comptes_enregistres + vus ))
            long_output+="  - ${site} : ${modele} ${identifiant} en service, ${vus} enregistrement(s), ${satellites} satellite(s) non supervisé(s)"$'\n' ;;
        indeterminee)
            (( nb_maitres++ )); (( nb_indeterminees++ ))
            long_output+="  - ${site} : ${modele} ${identifiant} indéterminée, ${non_collectes} compte(s) non collecté(s)"$'\n' ;;
        hs)
            (( nb_maitres++ )); (( nb_hs++ ))
            combines_touches=$(( combines_touches + comptes_dect ))
            (( nb_aff < MAX_DETAIL )) && { detail_hs+="${modele} ${identifiant}@${site} (${comptes_dect} combiné(s) injoignable(s), ${satellites} satellite(s)) / "; (( nb_aff++ )); }
            long_output+="  - ${site} : ${modele} ${identifiant} HS, aucun des ${comptes_dect} compte(s) DECT enregistré"$'\n' ;;
    esac
done <<< "$lignes"
(( nb_hs > nb_aff )) && detail_hs+="(+$(( nb_hs - nb_aff )) autres) / "

perf="'bornes_maitres'=${nb_maitres};;;0 'bornes_hs'=${nb_hs};;1;0 'bornes_en_service'=${nb_service};;;0 'combines_injoignables'=${combines_touches};;;0 'enregistrements_via_bornes'=${comptes_enregistres};;;0 'satellites_non_supervises'=${nb_satellites_total};;;0 'bornes_non_raccordees'=${nb_non_raccordees};;;0"

if (( nb_maitres == 0 )); then
    echo "OK - Aucune borne DECT maître sur un site équipé de combinés (${nb_non_raccordees} borne(s) en stock, ${nb_satellites_total} satellite(s)) | ${perf}"
    printf '%s' "$long_output"
    exit $STATE_OK
fi
if (( nb_hs > 0 )); then
    echo "CRITICAL - ${nb_hs}/${nb_maitres} borne(s) DECT maître(s) HS -> ${detail_hs% / } | ${perf}"
    printf '%s' "$long_output"
    exit $STATE_CRITICAL
fi
if (( nb_indeterminees > 0 )); then
    echo "UNKNOWN - ${nb_indeterminees}/${nb_maitres} borne(s) DECT non évaluable(s) : collecte des comptes incomplète | ${perf}"
    printf '%s' "$long_output"
    exit $STATE_UNKNOWN
fi
echo "OK - ${nb_service}/${nb_maitres} borne(s) DECT maître(s) en service, ${comptes_enregistres} enregistrement(s) de combinés, ${nb_satellites_total} satellite(s) non supervisable(s) par l'API | ${perf}"
printf '%s' "$long_output"
exit $STATE_OK
