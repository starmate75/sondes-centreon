#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_trunk_enregistrement.sh
# Description : Équipements réellement enregistrés sur les trunks SIP Sewan.
#               C'est le pendant, côté opérateur, de ce que check_sewan_postes_endpoints_sip
#               fait pour les postes : un trunk peut être ACTIVE, facturé et
#               correctement configuré alors qu'aucun IPBX ne s'y enregistre
#               plus — auquel cas il ne passe plus un seul appel et
#               check_sewan_trunk.sh le voit vert. Contrôle aussi le bail
#               d'enregistrement, dont l'expiration sans renouvellement
#               précède la coupure.
# Date        : 2026-12-22
# Version     : 1.3
# Usage       : ./check_sewan_trunk_enregistrement.sh [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-e <sec>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Enregistrements des trunks de l'organisation par défaut :
#   ./check_sewan_trunk_enregistrement.sh
#
#   Critique dès le premier trunk sans équipement enregistré :
#   ./check_sewan_trunk_enregistrement.sh -w 1 -c 1
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_trunk_enregistrement.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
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
readonly SEUIL_W_DEFAUT=1
readonly SEUIL_C_DEFAUT=1
readonly EXPIRATION_DEFAUT=300
readonly TAILLE_LOT=20

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-e <sec>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -w  Nombre de trunks sans équipement enregistré -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Nombre de trunks sans équipement enregistré -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -e  Bail restant en secondes sous lequel un enregistrement est signalé (défaut: ${EXPIRATION_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Tous les trunks actifs ont au moins un équipement enregistré"
    echo "  1 = WARNING  Trunks sans équipement sous le seuil -c, ou bail(s) proche(s) d'expirer"
    echo "  2 = CRITICAL Nombre de trunks sans équipement enregistré au-dessus du seuil -c"
    echo "  3 = UNKNOWN  API injoignable, accès refusé, ou aucun trunk actif"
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
seuil_warning="$SEUIL_W_DEFAUT"
seuil_critical="$SEUIL_C_DEFAUT"
seuil_expiration="$EXPIRATION_DEFAUT"

while getopts "o:C:w:c:e:t:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        e) seuil_expiration="$OPTARG" ;;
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

    # Seconde tentative si le budget le permet : Centreon tue une sonde au bout de
    # 60 s, et l'API Sewan a des lenteurs isolées (timeouts du 2026-09-25).
    local essai
    for essai in 1 2; do
        # Budget commun à tous les appels : les pages s'additionnent, Centreon coupe à 60 s
        if (( SECONDS >= 52 )); then
            ERREUR_GQL="Délai de 52 s épuisé avant la fin de la lecture (API lente ou trop de pages)"
            return 3
        fi
        reponse=$(curl -s --max-time $(( SECONDS + timeout_api > 54 ? 54 - SECONDS : timeout_api )) --connect-timeout 5 \
            "${entetes_auth[@]}" \
            -H "Content-Type: application/json" \
            -X POST --data "$corps" \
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

readonly REQ_TRUNKS='query($org: UUID!, $p: Pagination) {
  trunk {
    listTrunks(organizationId: $org, pagination: $p) {
      edges { trunkId name status channels }
      pageInfo { count nbPage page }
    }
  }
}'

# Seuls les trunks en service sont interrogés : un trunk résilié ou en cours de
# création n'a ni enregistrement, ni règle, ni numéro à contrôler.
trunks=""
page=1
nb_pages=1

while (( page <= nb_pages )); do
    vars=$(jq -nc --arg org "$organisation" --argjson page "$page" --argjson limit "$LIMITE_PAGE" \
        '{org:$org, p:{page:$page, limit:$limit}}')
    if ! appel_graphql "$REQ_TRUNKS" "$vars"; then
        echo "UNKNOWN - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi
    lignes=$(echo "$REPONSE_GQL" | jq -r '
        .data.trunk.listTrunks.edges[]?
        | select(.status == "ACTIVE")
        | [ .trunkId, (.name // "sans nom"), (.channels // 0) ]
        | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)
    [[ -n "$lignes" ]] && trunks+="${lignes}"$'\n'
    nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.trunk.listTrunks.pageInfo.nbPage // 1' 2>/dev/null)
    [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
    (( page++ ))
done

declare -A nom_trunk canaux_trunk
ids_trunks=()
# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r id nom canaux; do
    [[ -z "$id" ]] && continue
    nom_trunk["$id"]="$nom"
    canaux_trunk["$id"]="$canaux"
    ids_trunks+=("$id")
done <<< "$trunks"

nb_trunks=${#ids_trunks[@]}
if (( nb_trunks == 0 )); then
    echo "UNKNOWN - Aucun trunk actif pour l'organisation ${etiquette_org}"
    exit $STATE_UNKNOWN
fi

# Les trunks sont interrogés par lots d'alias : une requête HTTP au lieu d'une
# par trunk, sans que le corps ne transite par un argument de commande.
resultats=$(mktemp) || { echo "UNKNOWN - Fichier temporaire non créable"; exit $STATE_UNKNOWN; }
trap 'rm -f "$resultats"' EXIT

indice=0
while (( indice < nb_trunks )); do
    corps_requete=""
    declarations=""
    variables="{}"
    rang=0
    while (( rang < TAILLE_LOT && indice + rang < nb_trunks )); do
        id="${ids_trunks[$((indice + rang))]}"
        declarations+="\$v${rang}: UUID!, "
        corps_requete+="    t${rang}: getTrunkDevicesRegistrations(trunkId: \$v${rang}) { deviceType deviceIdentity devicePath expirationTimeUtc }"$'\n'
        variables=$(jq -nc --argjson v "$variables" --arg k "v${rang}" --arg id "$id" '$v + {($k): $id}')
        (( rang++ ))
    done

    requete="query(${declarations%, }) {
  trunk {
${corps_requete}  }
}"
    if ! appel_graphql "$requete" "$variables"; then
        echo "UNKNOWN - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi

    printf '%s\n' "${ids_trunks[@]:$indice:$rang}" > "${resultats}.ids"
    jq -c --rawfile ids "${resultats}.ids" '
        ($ids | rtrimstr("\n") | split("\n")) as $liste
        | .data.trunk as $bloc
        | range(0; $liste | length) as $r
        | { id: $liste[$r], valeur: ($bloc["t\($r)"]) }' >> "$resultats" 2>/dev/null <<< "$REPONSE_GQL"
    rm -f "${resultats}.ids"

    indice=$(( indice + rang ))
done

nb_muets=0; nb_enregistres=0; nb_bail_court=0; total_equipements=0
detail_muets=""; detail_bail=""
nb_m_aff=0; nb_b_aff=0
maintenant=$(date +%s)

while IFS=$'\x1f' read -r id nb_equipements plus_proche; do
    [[ -z "$id" ]] && continue
    nom="${nom_trunk[$id]:-$id}"
    [[ "$nb_equipements" =~ ^[0-9]+$ ]] || nb_equipements=0
    total_equipements=$(( total_equipements + nb_equipements ))

    if (( nb_equipements == 0 )); then
        (( nb_muets++ ))
        (( nb_m_aff < MAX_DETAIL )) && { detail_muets+="${nom} / "; (( nb_m_aff++ )); }
        continue
    fi
    (( nb_enregistres++ ))

    # expirationTimeUtc est une date absolue : le bail restant s'en déduit
    if [[ -n "$plus_proche" ]]; then
        expire_epoch=$(date -d "$plus_proche" +%s 2>/dev/null)
        if [[ -n "$expire_epoch" ]]; then
            restant=$(( expire_epoch - maintenant ))
            if (( restant < seuil_expiration )); then
                (( nb_bail_court++ ))
                (( nb_b_aff < MAX_DETAIL )) && { detail_bail+="${nom}(${restant}s) / "; (( nb_b_aff++ )); }
            fi
        fi
    fi
done < <(jq -r '
    [ .id,
      ((.valeur // []) | length),
      (((.valeur // []) | map(.expirationTimeUtc // empty) | sort | first) // "") ]
    | map(if . == null then "" else tostring end) | join("\u001f")' "$resultats" 2>/dev/null)

(( nb_muets      > nb_m_aff )) && detail_muets+="(+$(( nb_muets - nb_m_aff )) autres) / "
(( nb_bail_court > nb_b_aff )) && detail_bail+="(+$(( nb_bail_court - nb_b_aff )) autres) / "

perf="'trunks_actifs'=${nb_trunks};;;0 'trunks_enregistres'=${nb_enregistres};;;0 'trunks_muets'=${nb_muets};${seuil_warning};${seuil_critical};0 'equipements'=${total_equipements};;;0 'bail_court'=${nb_bail_court};;;0"

if (( nb_muets >= seuil_critical )); then
    echo "CRITICAL - ${nb_muets}/${nb_trunks} trunk(s) actif(s) sans équipement enregistré -> ${detail_muets% / } | ${perf}"
    exit $STATE_CRITICAL
elif (( nb_muets >= seuil_warning )); then
    echo "WARNING - ${nb_muets}/${nb_trunks} trunk(s) actif(s) sans équipement enregistré -> ${detail_muets% / } | ${perf}"
    exit $STATE_WARNING
elif (( nb_bail_court > 0 )); then
    echo "WARNING - ${nb_bail_court} trunk(s) avec un bail d'enregistrement < ${seuil_expiration}s -> ${detail_bail% / } | ${perf}"
    exit $STATE_WARNING
else
    echo "OK - ${nb_trunks} trunk(s) actif(s), ${total_equipements} équipement(s) enregistré(s) | ${perf}"
    exit $STATE_OK
fi
