#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_trunk.sh
# Description : État des trunks SIP d'une organisation Sewan. Sépare les trunks
#               réellement coupés (DISCONNECTED, SUSPENDED, CREATION_FAILED
#               -> CRITICAL) des trunks dégradés ou en transition (INACTIVE,
#               *_IN_PROGRESS, ou porteurs d'un code d'erreur -> WARNING).
#               Les trunks TERMINATED sont une fin de vie voulue : comptés à
#               part et jamais alarmants.
# Date        : 2026-12-22
# Version     : 1.3
# Usage       : ./check_sewan_trunk.sh -o <organizationId> [-C <conf>] [-t <sec>] [-T]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   État des trunks d'une organisation :
#   ./check_sewan_trunk.sh -o 3f2a1b4c-0000-0000-0000-000000000000
#
#   Organisation prise dans le fichier de credentials, trunks résiliés inclus :
#   ./check_sewan_trunk.sh -T
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_trunk.sh -o $_HOSTSEWANORGID$
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly TIMEOUT_DEFAUT=25
readonly LIMITE_PAGE=100
readonly MAX_DETAIL=15
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3


afficher_aide() {
    echo "Usage : $(basename "$0") -o <organizationId> [-C <conf>] [-t <sec>] [-T]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -T  Compter aussi les trunks TERMINATED dans le total"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Tous les trunks actifs"
    echo "  1 = WARNING  Trunk(s) dégradé(s), en transition ou porteur(s) d'un code d'erreur"
    echo "  2 = CRITICAL Trunk(s) coupé(s) : DISCONNECTED, SUSPENDED ou CREATION_FAILED"
    echo "  3 = UNKNOWN  API injoignable, accès refusé, ou réponse illisible"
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
timeout_api="$TIMEOUT_DEFAUT"
inclure_termines=0

while getopts "o:C:t:Th" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        T) inclure_termines=1 ;;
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

# Exécute une requête GraphQL. Le résultat est déposé dans REPONSE_GQL et le
# message d'erreur éventuel dans ERREUR_GQL : passer par des variables plutôt
# que par stdout évite la substitution de commande, dont le sous-shell
# empêcherait toute sortie UNKNOWN d'interrompre la sonde.
# Retour : 0 succès, 3 erreur fatale (réseau, accès refusé), 1 erreur métier
# renvoyée par le serveur — à l'appelant de décider si elle est bloquante.
REPONSE_GQL=""
ERREUR_GQL=""
appel_graphql() {
    local requete="$1" variables="${2:-null}"
    local corps reponse curl_exit code_gql erreur_gql

    REPONSE_GQL=""
    ERREUR_GQL=""

    corps=$(jq -nc --arg q "$requete" --argjson v "$variables" '{query:$q, variables:$v}') || {
        ERREUR_GQL="Construction de la requête GraphQL impossible"
        return 3
    }

    # Le corps part par l'entrée standard : une requête portant des centaines
    # d'identifiants dépasserait la taille maximale d'un argument (128 Ko).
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
        ERREUR_GQL="Erreur GraphQL Sewan : ${erreur_gql}"
        return 1
    fi

    REPONSE_GQL="$reponse"
    return 0
}

readonly REQUETE_GQL='query($org: UUID!, $pagination: Pagination) {
  trunk {
    listTrunks(organizationId: $org, pagination: $pagination) {
      edges { trunkId name status channels sitesCount numbersCount messageCodes organization { name } }
      pageInfo { count nbPage page }
    }
  }
}'

# Récupération paginée de tous les trunks de l'organisation
trunks=""
page=1
nb_pages=1

while (( page <= nb_pages )); do
    vars=$(jq -nc --arg org "$organisation" --argjson page "$page" --argjson limit "$LIMITE_PAGE" \
        '{org:$org, pagination:{page:$page, limit:$limit}}')

    if ! appel_graphql "$REQUETE_GQL" "$vars"; then
        echo "UNKNOWN - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi
    if ! echo "$REPONSE_GQL" | jq -e '.data.trunk.listTrunks' &>/dev/null; then
        echo "UNKNOWN - Réponse API Sewan illisible (listTrunks absent) — schéma modifié ?"
        exit $STATE_UNKNOWN
    fi

    lignes=$(echo "$REPONSE_GQL" | jq -r '
        .data.trunk.listTrunks.edges[]?
        | [ .name,
            .status,
            (.channels // 0),
            (.sitesCount // 0),
            (.numbersCount // 0),
            ((.messageCodes // []) | join(",")) ]
        | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)
    [[ -n "$lignes" ]] && trunks+="${lignes}"$'\n'

    nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.trunk.listTrunks.pageInfo.nbPage // 1' 2>/dev/null)
    [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
    (( page++ ))
done

# Analyse
nb_total=0; nb_actifs=0; nb_degrades=0; nb_coupes=0; nb_termines=0; canaux=0
detail_coupes=""; detail_degrades=""
nb_c_aff=0; nb_d_aff=0
pire=$STATE_OK

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r nom statut nb_canaux nb_sites nb_numeros codes; do
    [[ -z "$nom" ]] && continue

    if [[ "$statut" == "TERMINATED" ]]; then
        (( nb_termines++ ))
        (( inclure_termines == 0 )) && continue
    fi

    (( nb_total++ ))
    [[ "$nb_canaux" =~ ^[0-9]+$ ]] && canaux=$(( canaux + nb_canaux ))

    case "$statut" in
        DISCONNECTED|SUSPENDED|CREATION_FAILED)
            (( nb_coupes++ )); pire=$STATE_CRITICAL
            (( nb_c_aff < MAX_DETAIL )) && { detail_coupes+="${nom}(${statut}) / "; (( nb_c_aff++ )); }
            ;;
        ACTIVE)
            if [[ -n "$codes" ]]; then
                (( nb_degrades++ )); (( pire < STATE_WARNING )) && pire=$STATE_WARNING
                (( nb_d_aff < MAX_DETAIL )) && { detail_degrades+="${nom}[${codes}] / "; (( nb_d_aff++ )); }
            else
                (( nb_actifs++ ))
            fi
            ;;
        TERMINATED)
            ;;
        *)
            (( nb_degrades++ )); (( pire < STATE_WARNING )) && pire=$STATE_WARNING
            (( nb_d_aff < MAX_DETAIL )) && { detail_degrades+="${nom}(${statut}) / "; (( nb_d_aff++ )); }
            ;;
    esac
done <<< "$trunks"

(( nb_coupes   > nb_c_aff )) && detail_coupes+="(+$(( nb_coupes - nb_c_aff )) autres) / "
(( nb_degrades > nb_d_aff )) && detail_degrades+="(+$(( nb_degrades - nb_d_aff )) autres) / "

if (( nb_total == 0 )); then
    if (( nb_termines > 0 )); then
        echo "OK - Aucun trunk actif dans le périmètre (${nb_termines} résilié(s)) | 'trunks_total'=0;;;0 'actifs'=0;;;0 'degrades'=0;;;0 'coupes'=0;;;0 'canaux'=0;;;0"
        exit $STATE_OK
    fi
    echo "UNKNOWN - Aucun trunk retourné pour l'organisation ${etiquette_org}"
    exit $STATE_UNKNOWN
fi

perf="'trunks_total'=${nb_total};;;0 'actifs'=${nb_actifs};;;0 'degrades'=${nb_degrades};;;0 'coupes'=${nb_coupes};;;0 'canaux'=${canaux};;;0"

if (( pire == STATE_CRITICAL )); then
    echo "CRITICAL - ${nb_coupes}/${nb_total} trunk(s) SIP coupé(s) -> ${detail_coupes}${detail_degrades:+dégradés : ${detail_degrades% / }} | ${perf}"
    exit $STATE_CRITICAL
elif (( pire == STATE_WARNING )); then
    echo "WARNING - ${nb_degrades}/${nb_total} trunk(s) SIP dégradé(s) -> ${detail_degrades% / } | ${perf}"
    exit $STATE_WARNING
else
    echo "OK - ${nb_total} trunk(s) SIP actif(s), ${canaux} canaux | ${perf}"
    exit $STATE_OK
fi
