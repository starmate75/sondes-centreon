#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_groupes_appels_calendriers.sh
# Description : Calendriers d'ouverture des groupes d'appels Sewan. Un groupe sans
#               calendrier répond 24h/24, jours fériés compris : les appels du 25
#               décembre sonnent dans un bureau vide, et rien ne le signale. Un
#               calendrier dépourvu de plage d'exception pour les fériés produit le
#               même effet, en plus discret.
# Date        : 2026-12-22
# Version     : 1.5
# Usage       : ./check_sewan_groupes_appels_calendriers.sh [-o <organizationId>] [-C <conf>] [-l <langue>] [-P <pays>] [-w <n>] [-c <n>] [-J] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Calendriers de tous les groupes d'appels :
#   ./check_sewan_groupes_appels_calendriers.sh
#
#   Ne signaler que les groupes sans aucun calendrier :
#   ./check_sewan_groupes_appels_calendriers.sh -J
#
#   Organisation belge :
#   ./check_sewan_groupes_appels_calendriers.sh -P BE -l fr
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_groupes_appels_calendriers.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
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
readonly LANGUE_DEFAUT="fr"
readonly PAYS_DEFAUT="FR"

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-l <langue>] [-P <pays>] [-w <n>] [-c <n>] [-J] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -l  Langue des libellés de jours fériés (défaut: ${LANGUE_DEFAUT})"
    echo "  -P  Pays des jours fériés (défaut: ${PAYS_DEFAUT})"
    echo "  -J  Ne pas exiger de plage d'exception pour les jours fériés"
    echo "  -w  Nombre de groupes en anomalie -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Nombre de groupes en anomalie -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -A  Activer les alertes (par défaut la sonde est informative et reste en OK)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Tous les groupes ont un calendrier et une exception fériés"
    echo "  1 = WARNING  Groupes en anomalie au-dessus du seuil -w"
    echo "  2 = CRITICAL Groupes en anomalie au-dessus du seuil -c"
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
langue="$LANGUE_DEFAUT"
pays="$PAYS_DEFAUT"
exiger_feries=1

alertes=0
while getopts "Ao:C:w:c:l:P:Jt:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) langue="$OPTARG" ;;
        P) pays="$OPTARG" ;;
        J) exiger_feries=0 ;;
        t) timeout_api="$OPTARG" ;;
        A) alertes=1 ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# Sonde informative : le constat est publié, sans alerte, sauf si -A est passé. Les
# pannes techniques (API, instantané) restent en UNKNOWN, sinon une sonde muette
# passerait pour une sonde verte.
emettre() {
    local etat="$1" message="$2" libelle="WARNING"
    (( etat == STATE_CRITICAL )) && libelle="CRITICAL"
    if (( alertes == 0 )); then
        echo "OK - [informatif] ${libelle} : ${message}"
        exit $STATE_OK
    fi
    echo "${libelle} - ${message}"
    exit "$etat"
}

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

readonly REQ_FERIES='query($langue: String!, $pays: String!) {
  callGroups {
    getHolidays(language: $langue, country: $pays) {
      country
      holidays { date name }
    }
  }
}'

vars=$(jq -nc --arg langue "$langue" --arg pays "$pays" '{langue:$langue, pays:$pays}')
if ! appel_graphql "$REQ_FERIES" "$vars"; then
    echo "UNKNOWN - ${ERREUR_GQL}"
    exit $STATE_UNKNOWN
fi
nb_feries=$(echo "$REPONSE_GQL" | jq -r '((.data.callGroups.getHolidays.holidays // []) | length)' 2>/dev/null)
[[ "$nb_feries" =~ ^[0-9]+$ ]] || nb_feries=0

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
        corps_requete+="    c${rang}: getCallGroupCalendars(callGroupId: \$v${rang}) { id hasBeenUpdated calendarRanges { isDefault label exceptionType isYearlyRecurring destinationType destination timeRanges { days startTime endTime isAllDay } } }"$'\n'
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
        | { id: $liste[$r], calendriers: (($bloc["c\($r)"]) // []) }' >> "$resultats" 2>/dev/null <<< "$REPONSE_GQL"

    indice=$(( indice + rang ))
done

# Trois situations distinctes, de la plus large a la plus discrete :
#  - aucun calendrier ;
#  - un calendrier mais aucune plage horaire (timeRanges vide) : le routage est le meme
#    a toute heure, ce que le simple comptage des calendarRanges ne montrait pas, la
#    plage par defaut existant toujours ;
#  - des horaires, mais aucune exception pour les jours feries.
# Dans les trois cas les appels du 25 decembre sonnent dans un bureau vide.
nb_examines=0; nb_sans_calendrier=0; nb_sans_horaire=0; nb_sans_ferie=0
nb_regles=0; nb_horaires=0
detail=""; nb_aff=0

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r id nb_cal nb_r nb_h nb_exc; do
    [[ -z "$id" ]] && continue
    (( nb_examines++ ))
    for compteur in nb_cal nb_r nb_h nb_exc; do
        [[ "${!compteur}" =~ ^[0-9]+$ ]] || printf -v "$compteur" '%s' 0
    done
    nb_regles=$(( nb_regles + nb_r ))
    nb_horaires=$(( nb_horaires + nb_h ))
    etiquette="${nom_groupe[$id]:-$id}@${site_groupe[$id]:-site inconnu}"

    if (( nb_cal == 0 )); then
        (( nb_sans_calendrier++ ))
        (( nb_aff < MAX_DETAIL )) && { detail+="${etiquette} [aucun calendrier] / "; (( nb_aff++ )); }
    elif (( nb_h == 0 )); then
        (( nb_sans_horaire++ ))
        (( nb_aff < MAX_DETAIL )) && { detail+="${etiquette} [aucune plage horaire, routage identique 24h/24] / "; (( nb_aff++ )); }
    elif (( exiger_feries == 1 && nb_exc == 0 )); then
        (( nb_sans_ferie++ ))
        (( nb_aff < MAX_DETAIL )) && { detail+="${etiquette} [horaires définis mais aucune exception jours fériés] / "; (( nb_aff++ )); }
    fi
done < <(jq -r '
    [ .id,
      (.calendriers | length),
      ([ .calendriers[] | (.calendarRanges // [])[] ] | length),
      ([ .calendriers[] | (.calendarRanges // [])[] | (.timeRanges // [])[] ] | length),
      ([ .calendriers[] | (.calendarRanges // [])[]
         | select((.exceptionType // "") != "") ] | length) ]
    | map(if . == null then "" else tostring end) | join("\u001f")' "$resultats" 2>/dev/null)

anomalies=$(( nb_sans_calendrier + nb_sans_horaire + nb_sans_ferie ))
(( anomalies > nb_aff )) && detail+="(+$(( anomalies - nb_aff )) autres) / "

perf="'groupes'=${nb_examines};;;0 'sans_calendrier'=${nb_sans_calendrier};;;0 'sans_plage_horaire'=${nb_sans_horaire};;;0 'sans_exception_feries'=${nb_sans_ferie};;;0 'regles_calendrier'=${nb_regles};;;0 'plages_horaires'=${nb_horaires};;;0 'jours_feries_connus'=${nb_feries};;;0 'anomalies'=${anomalies};${seuil_warning};${seuil_critical};0"
libelle="groupe(s) d'appels dont le routage ne varie ni selon l'heure ni les jours fériés"

if (( anomalies >= seuil_critical )); then
    emettre "$STATE_CRITICAL" "${anomalies}/${nb_examines} ${libelle} -> ${detail% / } | ${perf}"
elif (( anomalies >= seuil_warning )); then
    emettre "$STATE_WARNING" "${anomalies}/${nb_examines} ${libelle} -> ${detail% / } | ${perf}"
fi
echo "OK - ${nb_examines} groupe(s) d'appels, ${nb_horaires} plage(s) horaire(s) sur ${nb_regles} règle(s) de calendrier, ${nb_feries} jour(s) férié(s) connu(s) pour ${pays} | ${perf}"
exit $STATE_OK
