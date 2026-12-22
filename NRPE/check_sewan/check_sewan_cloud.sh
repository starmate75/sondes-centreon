#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_cloud.sh
# Description : Socle cloud Sewan de l'organisation : machines virtuelles allumées et
#               éteintes, datacentres virtuels, trunks cloud, et couverture réelle
#               de l'antivirus managé. L'écart entre licences de sécurité souscrites
#               et agents effectivement actifs est la seule mesure des machines qui
#               sont facturées protégées sans l'être.
# Date        : 2026-12-22
# Version     : 1.3
# Usage       : ./check_sewan_cloud.sh [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Socle cloud de l'organisation par défaut :
#   ./check_sewan_cloud.sh
#
#   Parc où tout agent de sécurité manquant est critique :
#   ./check_sewan_cloud.sh -w 1 -c 1
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_cloud.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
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
readonly SEUIL_C_DEFAUT=5
readonly TAILLE_LOT=20

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -w  Nombre d'anomalies -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Nombre d'anomalies -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Trunks cloud actifs et couverture de sécurité complète"
    echo "  1 = WARNING  Anomalies au-dessus du seuil -w"
    echo "  2 = CRITICAL Anomalies au-dessus du seuil -c"
    echo "  3 = UNKNOWN  API injoignable, accès refusé, ou aucune ressource cloud"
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

while getopts "o:C:w:c:t:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;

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

readonly REQ_CLOUD='query($org: UUID!, $pg: Pagination) {
  cloud {
    getSummary(organizationId: $org, providers: [cloud_dc, cloud_hds]) {
      vps { total on off }
      cdc { on totalVm totalVdc }
      hds { on totalVm totalVdc }
    }
    getCloudTrunkSummary(clientOrganizationId: $org) { active inactive total }
    getCrowdStrikeProducts(clientOrganizationId: $org, pagination: $pg) {
      edges { cid productType quantity activeAgents }
    }
  }
}'

vars=$(jq -nc --arg org "$organisation" --argjson limit "$LIMITE_PAGE" '{org:$org, pg:{page:1, limit:$limit}}')
if ! appel_graphql "$REQ_CLOUD" "$vars"; then
    echo "UNKNOWN - ${ERREUR_GQL}"
    exit $STATE_UNKNOWN
fi

lecture=$(echo "$REPONSE_GQL" | jq -r '
    .data.cloud as $c
    | ( ($c.getSummary.vps.total // 0) + ($c.getSummary.cdc.totalVm // 0)
        + ($c.getSummary.hds.totalVm // 0) ) as $total
    | ( ($c.getSummary.vps.on // 0) + ($c.getSummary.cdc.on // 0)
        + ($c.getSummary.hds.on // 0) ) as $allumees
    | ( [ ($c.getCrowdStrikeProducts.edges // [])[] | (.quantity // 0) ] | add // 0 ) as $licences
    | ( [ ($c.getCrowdStrikeProducts.edges // [])[] | (.activeAgents // 0) ] | add // 0 ) as $agents
    | [ $total, $allumees,
        (($c.getSummary.cdc.totalVdc // 0) + ($c.getSummary.hds.totalVdc // 0)),
        ($c.getCloudTrunkSummary.total // 0),
        ($c.getCloudTrunkSummary.inactive // 0),
        $licences, $agents ]
    | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
IFS=$'\x1f' read -r vm_total vm_on vdc trunks_total trunks_ko licences agents <<< "$lecture"

for compteur in vm_total vm_on vdc trunks_total trunks_ko licences agents; do
    [[ "${!compteur}" =~ ^[0-9]+$ ]] || printf -v "$compteur" '%s' 0
done

if (( vm_total == 0 && trunks_total == 0 && licences == 0 )); then
    echo "UNKNOWN - Aucune ressource cloud souscrite pour l'organisation ${etiquette_org}"
    exit $STATE_UNKNOWN
fi

# Un agent de sécurité manquant est une licence payée sur une machine qui n'est
# pas protégée : l'écart entre le nombre de licences et le nombre d'agents actifs
# est la seule mesure de la couverture réelle.
agents_manquants=$(( licences - agents ))
(( agents_manquants < 0 )) && agents_manquants=0
vm_off=$(( vm_total - vm_on ))
(( vm_off < 0 )) && vm_off=0

anomalies=$(( agents_manquants + trunks_ko ))
detail=""
(( agents_manquants > 0 )) && detail+="${agents_manquants} agent(s) de sécurité manquant(s) sur ${licences} licence(s) / "
(( trunks_ko > 0 )) && detail+="${trunks_ko}/${trunks_total} trunk(s) cloud inactif(s) / "

perf="'vm_total'=${vm_total};;;0 'vm_allumees'=${vm_on};;;0 'vm_eteintes'=${vm_off};;;0 'datacentres_virtuels'=${vdc};;;0 'trunks_cloud'=${trunks_total};;;0 'trunks_cloud_inactifs'=${trunks_ko};;;0 'licences_securite'=${licences};;;0 'agents_securite'=${agents};;;0 'agents_manquants'=${agents_manquants};${seuil_warning};${seuil_critical};0"

if (( anomalies >= seuil_critical )); then
    echo "CRITICAL - ${anomalies} anomalie(s) sur le socle cloud -> ${detail% / } | ${perf}"
    exit $STATE_CRITICAL
elif (( anomalies >= seuil_warning )); then
    echo "WARNING - ${anomalies} anomalie(s) sur le socle cloud -> ${detail% / } | ${perf}"
    exit $STATE_WARNING
fi
echo "OK - ${vm_on}/${vm_total} machine(s) virtuelle(s) allumée(s) sur ${vdc} datacentre(s) virtuel(s), ${trunks_total} trunk(s) cloud, ${agents}/${licences} agent(s) de sécurité actif(s) | ${perf}"
exit $STATE_OK
