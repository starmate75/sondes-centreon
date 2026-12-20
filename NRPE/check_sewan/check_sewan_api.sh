#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_api.sh
# Description : Point d'entrée de la supervision TOIP Sewan. Vérifie que
#               l'API GraphQL Sophia3 répond, que le jeton est encore valide
#               et donne accès à l'organisation supervisée, et mesure le temps
#               de réponse. Le test lit l'organisation (getOrganization) et non
#               l'identité du porteur (getIdentity) : le compte d'API est un
#               compte de service Keycloak dont l'identité Sewan peut ne pas
#               exister, alors que c'est l'organisation que toutes les sondes
#               interrogent. Sert de sonde chapeau : si elle tombe, toutes les
#               autres sondes check_sewan_* remontent UNKNOWN pour la même cause.
# Date        : 2026-08-31
# Version     : 1.2
# Usage       : ./check_sewan_api.sh [-o <organizationId>] [-C <conf>] [-w <sec>] [-c <sec>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle simple, organisation lue dans le fichier de credentials :
#   ./check_sewan_api.sh
#
#   Organisation précisée, seuils de latence resserrés :
#   ./check_sewan_api.sh -o 3f2a9c1e-0000-4000-8000-000000000000 -w 2 -c 5
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   La sonde interroge une API cloud : l'adresse de l'hôte Centreon n'est
#   pas utilisée, seul le flux HTTPS sortant compte.
#   Commande Centreon :
#   $USER1$/check_sewan_api.sh -w $ARG1$ -c $ARG2$
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly SEUIL_W_DEFAUT=3
readonly SEUIL_C_DEFAUT=8
readonly TIMEOUT_DEFAUT=20
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-w <sec>] [-c <sec>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -w  Temps de réponse en secondes -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Temps de réponse en secondes -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -t  Timeout de l'appel API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       API joignable, jeton valide, latence sous les seuils"
    echo "  1 = WARNING  Latence au-dessus du seuil -w"
    echo "  2 = CRITICAL Latence au-dessus du seuil -c"
    echo "  3 = UNKNOWN  API injoignable, jeton refusé, organisation inaccessible, ou réponse illisible"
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
seuil_warning="$SEUIL_W_DEFAUT"
seuil_critical="$SEUIL_C_DEFAUT"
timeout_api="$TIMEOUT_DEFAUT"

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

# Les deux modes d'accès sont exclusifs côté serveur mais cumulables ici sans risque
entetes_auth=()
[[ -n "${SEWAN_TOKEN:-}"  ]] && entetes_auth+=(-H "${SEWAN_ENTETE_AUTH} ${SEWAN_TOKEN}")
[[ -n "${SEWAN_COOKIE:-}" ]] && entetes_auth+=(-H "Cookie: ${SEWAN_COOKIE}")

requete=$(jq -nc --arg org "$organisation" \
    '{query: "query($id: ID!) { organization { getOrganization(id: $id) { id name } } }", variables: {id: $org}}')

# %{time_total} et %{http_code} sont concaténés en fin de corps, séparés par |
reponse_brute=$(curl -s --max-time "$timeout_api" --connect-timeout 5 \
    -w '\n%{http_code}|%{time_total}' \
    "${entetes_auth[@]}" \
    -H "Content-Type: application/json" \
    -X POST --data "$requete" \
    "$SEWAN_URL_API" 2>/dev/null)
curl_exit=$?

if [[ $curl_exit -ne 0 ]]; then
    echo "UNKNOWN - API Sewan injoignable sur ${SEWAN_URL_API} (curl exit: ${curl_exit} - $(traduire_erreur_curl "$curl_exit"))"
    exit $STATE_UNKNOWN
fi

metriques="${reponse_brute##*$'\n'}"
corps="${reponse_brute%$'\n'*}"
code_http="${metriques%%|*}"
temps_total="${metriques##*|}"

if [[ "$code_http" == "401" || "$code_http" == "403" ]]; then
    echo "UNKNOWN - Jeton Sewan refusé par l'API (HTTP ${code_http}) — jeton expiré ou révoqué"
    exit $STATE_UNKNOWN
fi
if [[ "$code_http" != "200" ]]; then
    echo "UNKNOWN - Réponse HTTP inattendue de l'API Sewan : ${code_http}"
    exit $STATE_UNKNOWN
fi

# Une erreur GraphQL arrive en HTTP 200 avec un tableau "errors" : à traiter à part
erreur_gql=$(echo "$corps" | jq -r '.errors[0].message // empty' 2>/dev/null)
code_gql=$(echo "$corps" | jq -r '.errors[0].extensions.code // empty' 2>/dev/null)
if [[ "$code_gql" == "UNAUTHENTICATED" || "$code_gql" == "FORBIDDEN" ]]; then
    echo "UNKNOWN - Accès Sewan refusé (${code_gql}) : ${erreur_gql} — jeton/session expiré"
    exit $STATE_UNKNOWN
fi
if [[ -n "$erreur_gql" ]]; then
    # Les erreurs des services internes Sewan arrivent avec un message générique
    # (« Entity not found ») ou réduit à un horodatage : la cause réelle
    # (« Organization not found », « Unknown identity ») est dans extensions.errors.
    cause_gql=$(echo "$corps" | jq -r '.errors[0].extensions.errors[0]?
        | .debug_message // .external.errors[0].debug_message // .title // empty' 2>/dev/null)
    echo "UNKNOWN - Erreur GraphQL renvoyée par l'API Sewan sur l'organisation ${etiquette_org} : ${erreur_gql}${cause_gql:+ (${cause_gql})}"
    exit $STATE_UNKNOWN
fi

identifiant=$(echo "$corps" | jq -r '.data.organization.getOrganization.id // empty' 2>/dev/null)
if [[ -z "$identifiant" ]]; then
    echo "UNKNOWN - Réponse API Sewan illisible (organisation absente) — schéma modifié ?"
    exit $STATE_UNKNOWN
fi
nom_organisation=$(echo "$corps" | jq -r '.data.organization.getOrganization.name // empty' 2>/dev/null)
detail="jeton valide pour l'organisation ${nom_organisation:-$identifiant}"

perf="'temps_reponse'=${temps_total}s;${seuil_warning};${seuil_critical};0"

# Comparaison flottante déléguée à awk : le temps de réponse curl est décimal
depasse=$(awk -v t="$temps_total" -v w="$seuil_warning" -v c="$seuil_critical" \
    'BEGIN { if (t >= c) print "c"; else if (t >= w) print "w"; else print "o" }')

case "$depasse" in
    c) echo "CRITICAL - API Sewan lente : ${temps_total}s (seuil ${seuil_critical}s) — ${detail} | ${perf}"
       exit $STATE_CRITICAL ;;
    w) echo "WARNING - API Sewan lente : ${temps_total}s (seuil ${seuil_warning}s) — ${detail} | ${perf}"
       exit $STATE_WARNING ;;
    *) echo "OK - API Sewan joignable en ${temps_total}s — ${detail} | ${perf}"
       exit $STATE_OK ;;
esac
