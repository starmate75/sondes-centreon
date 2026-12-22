#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_groupes_appels_debordements.sh
# Description : Règles de débordement des groupes d'appels Sewan. Un groupe sans règle
#               raccroche au nez de l'appelant dès que la file est pleine ou qu'aucun
#               agent n'est disponible : l'appel est perdu sans trace, et le groupe
#               reste vert. Signale aussi les règles pointant explicitement sur
#               HANGUP, qui produisent le même résultat de façon délibérée.
# Date        : 2026-12-22
# Version     : 1.4
# Usage       : ./check_sewan_groupes_appels_debordements.sh [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-D] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Règles de débordement de tous les groupes d'appels :
#   ./check_sewan_groupes_appels_debordements.sh
#
#   Ne signaler que les groupes sans aucune règle (HANGUP toléré) :
#   ./check_sewan_groupes_appels_debordements.sh -D
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_groupes_appels_debordements.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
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
readonly SEUIL_C_DEFAUT=3
readonly TAILLE_LOT=20

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-D] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -w  Nombre de groupes exposés -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Nombre de groupes exposés -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -D  Tolérer les règles de débordement pointant sur HANGUP"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Tous les groupes ont une sortie de file autre que le raccroché"
    echo "  1 = WARNING  Groupes exposés au-dessus du seuil -w"
    echo "  2 = CRITICAL Groupes exposés au-dessus du seuil -c"
    echo "  3 = UNKNOWN  API injoignable, accès refusé, ou aucun groupe d'appels"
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
exiger_destination=1

while getopts "o:C:w:c:Dt:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        D) exiger_destination=0 ;;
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

readonly REQ_GROUPES='query($org: UUID, $p: Pagination) {
  callGroups {
    getCallGroups(organizationId: $org, pagination: $p) {
      edges { id name siteName callDispatchMode }
      pageInfo { count nbPage page }
    }
  }
}'

groupes=""
page=1
nb_pages=1

while (( page <= nb_pages )); do
    vars=$(jq -nc --arg org "$organisation" --argjson page "$page" --argjson limit "$LIMITE_PAGE" \
        '{org:$org, p:{page:$page, limit:$limit}}')
    if ! appel_graphql "$REQ_GROUPES" "$vars"; then
        echo "UNKNOWN - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi
    lignes=$(echo "$REPONSE_GQL" | jq -r '
        .data.callGroups.getCallGroups.edges[]?
        | [ .id, (.name // "sans nom"), (.siteName // "site inconnu"), (.callDispatchMode // "") ]
        | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)
    [[ -n "$lignes" ]] && groupes+="${lignes}"$'\n'
    nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.callGroups.getCallGroups.pageInfo.nbPage // 1' 2>/dev/null)
    [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
    (( page++ ))
done

declare -A nom_groupe site_groupe mode_groupe
ids_groupes=()
# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r id nom site mode; do
    [[ -z "$id" ]] && continue
    nom_groupe["$id"]="$nom"
    site_groupe["$id"]="$site"
    mode_groupe["$id"]="$mode"
    ids_groupes+=("$id")
done <<< "$groupes"

nb_groupes=${#ids_groupes[@]}
if (( nb_groupes == 0 )); then
    echo "UNKNOWN - Aucun groupe d'appels pour l'organisation ${etiquette_org}"
    exit $STATE_UNKNOWN
fi

resultats=$(mktemp) || { echo "UNKNOWN - Fichier temporaire non créable"; exit $STATE_UNKNOWN; }
trap 'rm -f "$resultats" "${resultats}.ids"' EXIT

indice=0
while (( indice < nb_groupes )); do
    corps_requete=""
    declarations=""
    variables="{}"
    rang=0
    while (( rang < TAILLE_LOT && indice + rang < nb_groupes )); do
        id="${ids_groupes[$((indice + rang))]}"
        declarations+="\$v${rang}: UUID!, "
        corps_requete+="    g${rang}: getCallGroupOverflowRules(callGroupId: \$v${rang}) { id overflowReason destinationType destination }"$'\n'
        variables=$(jq -nc --argjson v "$variables" --arg k "v${rang}" --arg id "$id" '$v + {($k): $id}')
        (( rang++ ))
    done

    requete="query(${declarations%, }) {
  callGroups {
${corps_requete}  }
}"
    if ! appel_graphql "$requete" "$variables"; then
        echo "UNKNOWN - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi

    printf '%s\n' "${ids_groupes[@]:$indice:$rang}" > "${resultats}.ids"
    jq -c --rawfile ids "${resultats}.ids" '
        ($ids | rtrimstr("\n") | split("\n")) as $liste
        | .data.callGroups as $bloc
        | range(0; $liste | length) as $r
        | { id: $liste[$r], regles: (($bloc["g\($r)"]) // []) }' >> "$resultats" 2>/dev/null <<< "$REPONSE_GQL"

    indice=$(( indice + rang ))
done

# Un groupe sans règle de débordement raccroche au nez de l'appelant dès que la
# file est pleine ou qu'aucun agent n'est disponible. Une règle qui pointe sur
# HANGUP fait la même chose, en pire : elle a été posée volontairement.
# Trois motifs font sortir un appel de la file : agent indisponible, file pleine,
# delai depasse. Verifier qu il existe "au moins une regle" laissait passer le groupe
# qui en couvre un seul : les appels sortant par les deux autres motifs sont perdus.
readonly MOTIFS_SORTIE="agent_unavailable queue_full timeout"
nb_examines=0; nb_sans_regle=0; nb_hangup=0; nb_regles=0; nb_partiels=0
detail=""; nb_aff=0

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r id nb_r nb_h motifs_hangup motifs_couverts; do
    [[ -z "$id" ]] && continue
    (( nb_examines++ ))
    [[ "$nb_r" =~ ^[0-9]+$ ]] || nb_r=0
    [[ "$nb_h" =~ ^[0-9]+$ ]] || nb_h=0
    nb_regles=$(( nb_regles + nb_r ))
    etiquette="${nom_groupe[$id]:-$id}@${site_groupe[$id]:-site inconnu}"

    manquants=""
    for motif in $MOTIFS_SORTIE; do
        [[ ",${motifs_couverts}," == *",${motif},"* ]] || manquants+="${motif},"
    done
    manquants="${manquants%,}"

    if (( nb_r == 0 )); then
        (( nb_sans_regle++ ))
        (( nb_aff < MAX_DETAIL )) && { detail+="${etiquette} [aucune règle] / "; (( nb_aff++ )); }
    elif [[ -n "$manquants" ]]; then
        (( nb_partiels++ ))
        (( nb_aff < MAX_DETAIL )) && { detail+="${etiquette} [aucune règle pour ${manquants}] / "; (( nb_aff++ )); }
    elif (( exiger_destination == 1 && nb_h > 0 )); then
        (( nb_hangup++ ))
        (( nb_aff < MAX_DETAIL )) && { detail+="${etiquette} [raccroche sur ${motifs_hangup}] / "; (( nb_aff++ )); }
    fi
done < <(jq -r '
    [ .id,
      (.regles | length),
      ([ .regles[] | select(.destinationType == "HANGUP") ] | length),
      ([ .regles[] | select(.destinationType == "HANGUP") | .overflowReason ] | join(",")),
      ([ .regles[] | .overflowReason ] | unique | join(",")) ]
    | map(if . == null then "" else tostring end) | join("\u001f")' "$resultats" 2>/dev/null)

anomalies=$(( nb_sans_regle + nb_partiels + nb_hangup ))
(( anomalies > nb_aff )) && detail+="(+$(( anomalies - nb_aff )) autres) / "

perf="'groupes'=${nb_examines};;;0 'sans_regle'=${nb_sans_regle};;;0 'couverture_partielle'=${nb_partiels};;;0 'raccroche'=${nb_hangup};;;0 'regles_total'=${nb_regles};;;0 'groupes_exposes'=${anomalies};${seuil_warning};${seuil_critical};0"

if (( anomalies >= seuil_critical )); then
    echo "CRITICAL - ${anomalies}/${nb_examines} groupe(s) d'appels perdent les appels en débordement -> ${detail% / } | ${perf}"
    exit $STATE_CRITICAL
elif (( anomalies >= seuil_warning )); then
    echo "WARNING - ${anomalies}/${nb_examines} groupe(s) d'appels perdent les appels en débordement -> ${detail% / } | ${perf}"
    exit $STATE_WARNING
fi
echo "OK - ${nb_examines} groupe(s) d'appels, ${nb_regles} règle(s) de débordement, aucun appel perdu en sortie de file | ${perf}"
exit $STATE_OK
