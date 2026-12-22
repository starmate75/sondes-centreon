#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_enregistrement_appels_export.sh
# Description : Export des enregistrements d'appels vers le dépôt FTP/SFTP du client, et
#               durée de rétention configurée. Un transfert en échec ne coupe aucun
#               service : il laisse simplement un trou dans l'archivage, invisible
#               jusqu'au jour où l'enregistrement est réclamé. La requête ne
#               sélectionne aucun identifiant ni secret du compte de dépôt.
# Date        : 2026-12-22
# Version     : 1.5
# Usage       : ./check_sewan_enregistrement_appels_export.sh [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Export d'enregistrements de l'organisation par défaut :
#   ./check_sewan_enregistrement_appels_export.sh
#
#   Parc soumis à obligation d'archivage : tout échec est critique :
#   ./check_sewan_enregistrement_appels_export.sh -w 1 -c 1
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_enregistrement_appels_export.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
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
readonly SEUIL_C_DEFAUT=10
readonly TAILLE_LOT=20

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -w  Nombre de transferts en échec -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Nombre de transferts en échec -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Aucun transfert en échec, ou export désactivé"
    echo "  1 = WARNING  Transferts en échec au-dessus du seuil -w"
    echo "  2 = CRITICAL Transferts en échec au-dessus du seuil -c"
    echo "  3 = UNKNOWN  API injoignable, accès refusé, ou export non configuré"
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

while getopts "o:C:w:c:t:Ah" opt; do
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

# getFTPConfiguration expose le mot de passe du compte de dépôt en clair : la
# requête ne sélectionne QUE les champs de fonctionnement, jamais l'identifiant
# ni le secret, pour qu'aucun credential ne transite ni ne finisse en journal.
# Le compteur d'échecs répond « Bad Request » tant qu'aucun export FTP n'est configuré,
# et l'erreur annulerait la configuration et la rétention lues dans la même requête :
# il n'est interrogé qu'une fois l'export constaté.
readonly REQ_EXPORT='query($org: UUID!) {
  voiceRecordings {
    getRetention(organizationId: $org) { retentionDays }
    getFTPConfiguration(organizationId: $org) { enabled protocol host port deleteAfterTransfer }
  }
}'
readonly REQ_ECHECS='query($org: UUID!) {
  voiceRecordings {
    countFailedFTPTransfers(organizationId: $org)
  }
}'

vars=$(jq -nc --arg org "$organisation" '{org:$org}')
if ! appel_graphql "$REQ_EXPORT" "$vars"; then
    echo "UNKNOWN - ${ERREUR_GQL}"
    exit $STATE_UNKNOWN
fi

lecture=$(echo "$REPONSE_GQL" | jq -r '
    .data.voiceRecordings as $v
    | [ ($v.getRetention.retentionDays // ""),
        $v.getFTPConfiguration.enabled,
        ($v.getFTPConfiguration.protocol // ""),
        ($v.getFTPConfiguration.host // ""),
        $v.getFTPConfiguration.deleteAfterTransfer ]
    | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
IFS=$'\x1f' read -r retention actif protocole hote purge <<< "$lecture"

if [[ -z "$actif" ]]; then
    echo "OK - Aucun export d'enregistrements configuré (rétention ${retention:-?} jours) | 'transferts_echoues'=0;${seuil_warning};${seuil_critical};0 'export_actif'=0;;;0;1 'retention_jours'=${retention:-0};;;0"
    exit $STATE_OK
fi
if [[ "$actif" != "true" ]]; then
    echo "OK - Export d'enregistrements désactivé pour l'organisation (rétention ${retention:-?} jours) | 'transferts_echoues'=0;${seuil_warning};${seuil_critical};0 'export_actif'=0;;;0;1 'retention_jours'=${retention:-0};;;0"
    exit $STATE_OK
fi

if ! appel_graphql "$REQ_ECHECS" "$vars"; then
    echo "UNKNOWN - ${ERREUR_GQL}"
    exit $STATE_UNKNOWN
fi
nb_echecs=$(echo "$REPONSE_GQL" | jq -r '.data.voiceRecordings.countFailedFTPTransfers
    | if type == "object" then (.count // .total // 0) else . end' 2>/dev/null)
[[ "$nb_echecs" =~ ^[0-9]+$ ]] || nb_echecs=0

# Un transfert en échec avec purge après dépôt est une perte sèche : le fichier
# reste chez Sewan, mais la copie attendue côté client n'existera jamais, et
# l'obligation d'archivage n'est pas tenue sans que rien ne le signale.
gravite_purge=""
[[ "$purge" == "true" ]] && gravite_purge=" [purge après transfert active]"

perf="'transferts_echoues'=${nb_echecs};${seuil_warning};${seuil_critical};0 'export_actif'=1;;;0;1 'retention_jours'=${retention:-0};;;0"
cible="${protocole:-?} vers ${hote:-?}"

if (( nb_echecs >= seuil_critical )); then
    echo "CRITICAL - ${nb_echecs} transfert(s) d'enregistrements en échec (${cible})${gravite_purge} | ${perf}"
    exit $STATE_CRITICAL
elif (( nb_echecs >= seuil_warning )); then
    echo "WARNING - ${nb_echecs} transfert(s) d'enregistrements en échec (${cible})${gravite_purge} | ${perf}"
    exit $STATE_WARNING
fi
echo "OK - Export d'enregistrements opérationnel (${cible}), aucun transfert en échec, rétention ${retention:-?} jours | ${perf}"
exit $STATE_OK
