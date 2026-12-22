#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_collaboration_meeting.sh
# Description : Licences du service de réunion Sewan (actives, inactives, en résiliation)
#               et disponibilité des bots d'enregistrement. Sonde de pilotage : une
#               licence inactive est payée sans être utilisée, une licence en
#               résiliation disparaîtra à date. Un bot en attente, lui, ne rejoint
#               aucune réunion — et cela ne se voit qu'au moment où le compte rendu
#               manque.
# Date        : 2026-12-22
# Version     : 1.4
# Usage       : ./check_sewan_collaboration_meeting.sh [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Licences de réunion de l'organisation par défaut :
#   ./check_sewan_collaboration_meeting.sh
#
#   Parc où plus de 5 licences dormantes doivent être reprises :
#   ./check_sewan_collaboration_meeting.sh -w 5 -c 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_collaboration_meeting.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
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
readonly SEUIL_W_DEFAUT=10
readonly SEUIL_C_DEFAUT=30
readonly TAILLE_LOT=20

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -w  Licences inactives ou en résiliation -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Licences inactives ou en résiliation -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Licences utilisées et bots opérationnels"
    echo "  1 = WARNING  Bot indisponible, ou licences dormantes au-dessus du seuil -w"
    echo "  2 = CRITICAL Licences dormantes au-dessus du seuil -c"
    echo "  3 = UNKNOWN  API injoignable, accès refusé, ou service non souscrit"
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

readonly REQ_MEETING='query($org: UUID!) {
  meeting {
    getSummaryCard(organizationId: $org) { activeLicense inactiveLicense terminatingLicense }
    getBots(organizationId: $org, page: 1, size: 100, recursive: true) {
      items { id name status }
      total
    }
  }
}'

vars=$(jq -nc --arg org "$organisation" '{org:$org}')
if ! appel_graphql "$REQ_MEETING" "$vars"; then
    echo "UNKNOWN - ${ERREUR_GQL}"
    exit $STATE_UNKNOWN
fi

lecture=$(echo "$REPONSE_GQL" | jq -r '
    .data.meeting as $m
    | [ ($m.getSummaryCard.activeLicense // 0),
        ($m.getSummaryCard.inactiveLicense // 0),
        ($m.getSummaryCard.terminatingLicense // 0),
        ($m.getBots.total // 0),
        ([ ($m.getBots.items // [])[] | select((.status // "") != "active") ] | length),
        ([ ($m.getBots.items // [])[] | select((.status // "") != "active")
           | "\(.name // .id)(\(.status // "?"))" ] | join(", ")) ]
    | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
IFS=$'\x1f' read -r actives inactives resiliation bots bots_ko detail_bots <<< "$lecture"

for compteur in actives inactives resiliation bots bots_ko; do
    [[ "${!compteur}" =~ ^[0-9]+$ ]] || printf -v "$compteur" '%s' 0
done

if (( actives == 0 && inactives == 0 && resiliation == 0 && bots == 0 )); then
    echo "UNKNOWN - Aucun service de réunion souscrit pour l'organisation ${etiquette_org}"
    exit $STATE_UNKNOWN
fi

# Une licence inactive est une licence payée que personne n'utilise ; une licence
# en résiliation est un service qui va disparaître à date. Les deux se pilotent,
# aucune des deux ne casse quoi que ce soit — d'où des seuils volontairement hauts.
gaspillage=$(( inactives + resiliation ))
perf="'licences_actives'=${actives};;;0 'licences_inactives'=${inactives};${seuil_warning};${seuil_critical};0 'licences_en_resiliation'=${resiliation};;;0 'bots'=${bots};;;0 'bots_indisponibles'=${bots_ko};;;0"

if (( bots_ko > 0 )); then
    echo "WARNING - ${bots_ko}/${bots} bot(s) de réunion indisponible(s) -> ${detail_bots} | ${perf}"
    exit $STATE_WARNING
fi
if (( gaspillage >= seuil_critical )); then
    echo "CRITICAL - ${inactives} licence(s) de réunion inactive(s) et ${resiliation} en résiliation sur ${actives} active(s) | ${perf}"
    exit $STATE_CRITICAL
elif (( gaspillage >= seuil_warning )); then
    echo "WARNING - ${inactives} licence(s) de réunion inactive(s) et ${resiliation} en résiliation sur ${actives} active(s) | ${perf}"
    exit $STATE_WARNING
fi
echo "OK - ${actives} licence(s) de réunion active(s), ${bots} bot(s) opérationnel(s) | ${perf}"
exit $STATE_OK
