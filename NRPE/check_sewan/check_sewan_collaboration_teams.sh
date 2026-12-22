#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_collaboration_teams.sh
# Description : Couplage Microsoft Teams de l'organisation Sewan : état de la configuration
#               de téléphonie Teams et fraîcheur de la synchronisation de l'annuaire
#               Microsoft. Une synchro figée ne casse rien tout de suite : elle laisse
#               les deux annuaires diverger jusqu'à ce qu'un arrivant se retrouve sans
#               téléphonie dans Teams.
# Date        : 2026-12-22
# Version     : 1.3
# Usage       : ./check_sewan_collaboration_teams.sh [-o <organizationId>] [-C <conf>] [-H <heures>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Couplage Teams de l'organisation par défaut :
#   ./check_sewan_collaboration_teams.sh
#
#   Synchro attendue au moins toutes les 12 heures :
#   ./check_sewan_collaboration_teams.sh -H 12
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_collaboration_teams.sh -o $_HOSTSEWANORGID$ -H $ARG1$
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
readonly TAILLE_LOT=20
readonly AGE_MAX_DEFAUT=26

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-H <heures>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -H  Âge maximal de la dernière synchro en heures (défaut: ${AGE_MAX_DEFAUT})"
    echo "  -w  Sans effet, conservé pour l'homogénéité des commandes Centreon"
    echo "  -c  Sans effet, conservé pour l'homogénéité des commandes Centreon"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Teams configuré et annuaire Microsoft à jour"
    echo "  1 = WARNING  Annuaire Microsoft désynchronisé"
    echo "  2 = CRITICAL Configuration Teams dégradée ou synchro figée"
    echo "  3 = UNKNOWN  API injoignable, accès refusé, ou aucun couplage déclaré"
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
age_max_heures="$AGE_MAX_DEFAUT"

while getopts "o:C:w:c:H:t:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        H) age_max_heures="$OPTARG" ;;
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

readonly REQ_TEAMS='query($org: UUID!) {
  microsoft {
    getMicrosoftTeamsTelephonyConfigurationStatus(orgId: $org) { status domainName }
    getMicrosoftAccountsSyncStatus(orgId: $org) { isStateUpToDate lastUpdated }
  }
}'

vars=$(jq -nc --arg org "$organisation" '{org:$org}')
if ! appel_graphql "$REQ_TEAMS" "$vars"; then
    echo "UNKNOWN - ${ERREUR_GQL}"
    exit $STATE_UNKNOWN
fi

lecture=$(echo "$REPONSE_GQL" | jq -r '
    .data.microsoft as $m
    | [ ($m.getMicrosoftTeamsTelephonyConfigurationStatus.status // ""),
        ($m.getMicrosoftTeamsTelephonyConfigurationStatus.domainName // ""),
        $m.getMicrosoftAccountsSyncStatus.isStateUpToDate,
        ($m.getMicrosoftAccountsSyncStatus.lastUpdated // "") ]
    | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
IFS=$'\x1f' read -r statut_conf domaine sync_ok derniere_maj <<< "$lecture"

if [[ -z "$statut_conf" && -z "$sync_ok" ]]; then
    echo "UNKNOWN - Aucun couplage Microsoft Teams déclaré pour l'organisation ${etiquette_org}"
    exit $STATE_UNKNOWN
fi

# L'annuaire Microsoft est la source des utilisateurs Teams : une synchro figée
# ne casse rien immédiatement, elle laisse simplement dériver les deux annuaires
# jusqu'à ce qu'un nouvel arrivant n'ait pas de téléphonie.
age_heures=-1
if [[ -n "$derniere_maj" ]]; then
    epoch_maj=$(date -d "$derniere_maj" +%s 2>/dev/null) || epoch_maj=""
    [[ -n "$epoch_maj" ]] && age_heures=$(( ($(date +%s) - epoch_maj) / 3600 ))
fi

anomalies=""
gravite=0

if [[ -n "$statut_conf" && "$statut_conf" != "CONFIGURED" ]]; then
    anomalies+="configuration téléphonie Teams en état ${statut_conf} / "
    gravite=2
fi
if [[ "$sync_ok" == "false" ]]; then
    anomalies+="annuaire Microsoft désynchronisé / "
    (( gravite < 1 )) && gravite=1
fi
if (( age_heures >= 0 && age_heures >= age_max_heures )); then
    anomalies+="dernière synchro il y a ${age_heures}h (seuil ${age_max_heures}h) / "
    (( gravite < 2 )) && gravite=2
fi

perf="'teams_configure'=$( [[ "$statut_conf" == "CONFIGURED" ]] && echo 1 || echo 0 );;;0;1 'annuaire_a_jour'=$( [[ "$sync_ok" == "true" ]] && echo 1 || echo 0 );;;0;1 'age_synchro'=$( (( age_heures >= 0 )) && echo "${age_heures}h" || echo "U" );;${age_max_heures};0"

resume="Teams ${statut_conf:-inconnu}${domaine:+ sur ${domaine}}"
case $gravite in
    2) echo "CRITICAL - ${resume} -> ${anomalies% / } | ${perf}"; exit $STATE_CRITICAL ;;
    1) echo "WARNING - ${resume} -> ${anomalies% / } | ${perf}"; exit $STATE_WARNING ;;
esac
echo "OK - ${resume}, annuaire Microsoft à jour$( (( age_heures >= 0 )) && echo " (synchro il y a ${age_heures}h)") | ${perf}"
exit $STATE_OK
