#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_groupes_appels.sh
# Description : Groupes d'appels d'une organisation Sewan et disponibilité de
#               leurs agents. Un groupe sans aucun agent connecté est un
#               standard muet : la route existe, le numéro sonne, personne ne
#               décroche — panne invisible pour les sondes d'état. Un groupe
#               dont trop peu d'agents sont connectés est signalé avant qu'il
#               ne bascule. Deux requêtes : la liste des groupes puis le
#               comptage des agents connectés, tous groupes en une passe.
# Date        : 2026-12-22
# Version     : 1.5
# Usage       : ./check_sewan_groupes_appels.sh [-o <organizationId>] [-C <conf>] [-w <taux>] [-t <sec>] [-e <groupes>] [-O <HH:MM-HH:MM>] [-J <jours>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Groupes d'appels de l'organisation par défaut :
#   ./check_sewan_groupes_appels.sh
#
#   WARNING sous 60 % d'agents connectés :
#   ./check_sewan_groupes_appels.sh -w 60
#
#   Exclure deux groupes saisonniers du verdict :
#   ./check_sewan_groupes_appels.sh -e 'Astreinte,Salon'
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_groupes_appels.sh -o $_HOSTSEWANORGID$ -w $ARG1$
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
readonly PLAGE_DEFAUT="08:00-20:00"
readonly JOURS_DEFAUT="1-6"
# Part d'agents non connectés dans un même groupe : sous 50 % le groupe décroche encore.
readonly SEUIL_W_DEFAUT=50
readonly SEUIL_C_DEFAUT=70

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-w <taux>] [-t <sec>] [-e <groupes>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -w  Part en % des agents d'un groupe non connectés -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Part en % des agents d'un groupe non connectés -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -e  Noms de groupes à ignorer, séparés par des virgules"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -O  Plage d'activité HH:MM-HH:MM, heure locale du poller (défaut: ${PLAGE_DEFAUT})"
    echo "  -J  Jours d'activité, 1 = lundi … 7 = dimanche, ex. 1-6 ou 1-5,7 (défaut: ${JOURS_DEFAUT})"
    echo "      Hors plage, WARNING et CRITICAL sont ramenés à OK ; -O 00:00-24:00 surveille en continu"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Tous les groupes ont assez d'agents connectés"
    echo "  1 = WARNING  Groupe(s) au-delà du seuil WARNING d'agents non connectés"
    echo "  2 = CRITICAL Groupe(s) au-delà du seuil CRITICAL d'agents non connectés"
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
seuil_warning="$SEUIL_W_DEFAUT"
seuil_critical="$SEUIL_C_DEFAUT"
groupes_exclus=""

plage_activite="$PLAGE_DEFAUT"
jours_activite="$JOURS_DEFAUT"

while getopts "O:J:o:C:w:c:e:t:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        e) groupes_exclus="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        O) plage_activite="$OPTARG" ;;
        J) jours_activite="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Plage d'activité ───────────────────────────────────────────────────────
# Magasins fermés et agents déconnectés font monter les taux d'appels perdus et
# vident les groupes d'appels sans qu'il y ait de panne : hors plage, un
# dépassement n'est pas une alerte.
if [[ ! "$plage_activite" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]-(([01][0-9]|2[0-3]):[0-5][0-9]|24:00)$ ]]; then
    echo "UNKNOWN - Plage d'activité invalide (-O) : ${plage_activite}"
    exit $STATE_UNKNOWN
fi
if [[ ! "$jours_activite" =~ ^[1-7](-[1-7])?(,[1-7](-[1-7])?)*$ ]]; then
    echo "UNKNOWN - Jours d'activité invalides (-J) : ${jours_activite}"
    exit $STATE_UNKNOWN
fi
debut_plage="${plage_activite%-*}"
fin_plage="${plage_activite#*-}"
debut_plage=$(( 10#${debut_plage%:*} * 60 + 10#${debut_plage#*:} ))
fin_plage=$(( 10#${fin_plage%:*} * 60 + 10#${fin_plage#*:} ))
jours_retenus=""
IFS=',' read -r -a morceaux_jours <<< "$jours_activite"
for morceau in "${morceaux_jours[@]}"; do
    if (( ${morceau%-*} > ${morceau#*-} )); then
        echo "UNKNOWN - Jours d'activité invalides (-J) : ${morceau} est à l'envers"
        exit $STATE_UNKNOWN
    fi
    for (( jour = ${morceau%-*}; jour <= ${morceau#*-}; jour++ )); do
        jours_retenus+="$jour"
    done
done
read -r jour_courant heure_courante minute_courante <<< "$(date '+%u %H %M')"
minutes_courantes=$(( 10#$heure_courante * 60 + 10#$minute_courante ))
hors_plage=1
if [[ "$jours_retenus" == *"$jour_courant"* ]]; then
    if (( debut_plage <= fin_plage )); then
        (( minutes_courantes >= debut_plage && minutes_courantes < fin_plage )) && hors_plage=0
    else
        (( minutes_courantes >= debut_plage || minutes_courantes < fin_plage )) && hors_plage=0
    fi
fi

# Termine sur une alerte ; hors plage d'activité elle devient OK, message et perfdata conservés
alerter() {
    local etat="$1" message="$2" libelle="WARNING"
    (( etat == STATE_CRITICAL )) && libelle="CRITICAL"
    if (( hors_plage == 1 )); then
        echo "OK - Hors plage d'activité (${plage_activite}, jours ${jours_activite}), ${libelle} non retenu : ${message}"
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

readonly REQ_GROUPES='query($org: UUID, $p: Pagination) {
  callGroups {
    getCallGroups(organizationId: $org, pagination: $p) {
      edges { id name siteName callDispatchMode enableSimultaneousCalls }
      pageInfo { count nbPage page }
    }
  }
}'

readonly REQ_AGENTS='query($ids: [UUID]!) {
  callGroups {
    getCallGroupLoggedMembersCount(callGroupIds: $ids) { callGroupId agentsCount loggedAgentsCount }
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
        | [ .id, (.name // "sans nom"), (.siteName // "site inconnu") ]
        | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)
    [[ -n "$lignes" ]] && groupes+="${lignes}"$'\n'
    nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.callGroups.getCallGroups.pageInfo.nbPage // 1' 2>/dev/null)
    [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
    (( page++ ))
done

# Filtrage des groupes exclus avant l'interrogation des agents : inutile de
# demander à l'API le détail de groupes dont on ne fera rien.
declare -A nom_groupe site_groupe
ids_retenus=()
nb_exclus=0

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r id nom site; do
    [[ -z "$id" ]] && continue
    if [[ -n "$groupes_exclus" ]]; then
        ignore=0
        IFS=',' read -ra motifs <<< "$groupes_exclus"
        for motif in "${motifs[@]}"; do
            motif="${motif#"${motif%%[![:space:]]*}"}"
            motif="${motif%"${motif##*[![:space:]]}"}"
            [[ -n "$motif" && "$nom" == *"$motif"* ]] && ignore=1
        done
        if (( ignore == 1 )); then
            (( nb_exclus++ ))
            continue
        fi
    fi
    nom_groupe["$id"]="$nom"
    site_groupe["$id"]="$site"
    ids_retenus+=("$id")
done <<< "$groupes"

nb_groupes=${#ids_retenus[@]}
if (( nb_groupes == 0 )); then
    if (( nb_exclus > 0 )); then
        echo "OK - Aucun groupe d'appels à surveiller (${nb_exclus} exclu(s)) | 'groupes_total'=0;;;0 'indisponibles'=0;;;0 'degrades'=0;;;0"
        exit $STATE_OK
    fi
    echo "UNKNOWN - Aucun groupe d'appels retourné pour l'organisation ${etiquette_org}"
    exit $STATE_UNKNOWN
fi

# Le tableau est construit en une seule passe : accumuler identifiant par
# identifiant ferait autant d'appels à jq que de groupes.
vars_agents=$(printf '%s\n' "${ids_retenus[@]}" | jq -R -s -c 'split("\n") | map(select(length > 0)) | {ids: .}')
if ! appel_graphql "$REQ_AGENTS" "$vars_agents"; then
    echo "UNKNOWN - ${ERREUR_GQL}"
    exit $STATE_UNKNOWN
fi

comptages=$(echo "$REPONSE_GQL" | jq -r '
    .data.callGroups.getCallGroupLoggedMembersCount[]?
    | [ .callGroupId, (.agentsCount // 0), (.loggedAgentsCount // 0) ]
    | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)

nb_muets=0; nb_degrades=0; nb_coupes=0; total_agents=0; total_loggues=0; nb_analyses=0
pire_taux=0; pire_groupe=""
detail_muets=""; detail_degrades=""
nb_m_aff=0; nb_d_aff=0
pire=$STATE_OK

while IFS=$'\x1f' read -r id agents loggues; do
    [[ -z "$id" ]] && continue
    (( nb_analyses++ ))
    [[ "$agents" =~ ^[0-9]+$ ]] || agents=0
    [[ "$loggues" =~ ^[0-9]+$ ]] || loggues=0
    total_agents=$(( total_agents + agents ))
    total_loggues=$(( total_loggues + loggues ))
    nom="${nom_groupe[$id]:-$id}"
    site="${site_groupe[$id]:-}"

    # Un groupe sans agent déclaré n'est pas en panne : il n'est pas encore armé
    if (( agents == 0 )); then
        continue
    fi
    if (( loggues == 0 )); then
        (( nb_muets++ )); (( nb_coupes++ )); pire=$STATE_CRITICAL
        pire_taux=100; pire_groupe="${nom}@${site}"
        (( nb_m_aff < MAX_DETAIL )) && { detail_muets+="${nom}@${site}(0/${agents}) / "; (( nb_m_aff++ )); }
        continue
    fi
    taux=$(awk -v l="$loggues" -v a="$agents" 'BEGIN { printf "%.0f", (a - l) * 100 / a }')
    (( taux > pire_taux )) && { pire_taux="$taux"; pire_groupe="${nom}@${site}"; }
    if (( taux >= seuil_critical )); then
        (( nb_coupes++ )); pire=$STATE_CRITICAL
        (( nb_d_aff < MAX_DETAIL )) && { detail_degrades+="${nom}@${site}(${loggues}/${agents}, ${taux}% absents) / "; (( nb_d_aff++ )); }
    elif (( taux >= seuil_warning )); then
        (( nb_degrades++ )); (( pire < STATE_WARNING )) && pire=$STATE_WARNING
        (( nb_d_aff < MAX_DETAIL )) && { detail_degrades+="${nom}@${site}(${loggues}/${agents}, ${taux}% absents) / "; (( nb_d_aff++ )); }
    fi
done <<< "$comptages"

(( nb_muets    > nb_m_aff )) && detail_muets+="(+$(( nb_muets - nb_m_aff )) autres) / "
(( nb_degrades > nb_d_aff )) && detail_degrades+="(+$(( nb_degrades - nb_d_aff )) autres) / "

if (( nb_analyses == 0 )); then
    echo "UNKNOWN - Comptage des agents indisponible pour les ${nb_groupes} groupe(s) retourné(s)"
    exit $STATE_UNKNOWN
fi

taux_global=$(awk -v l="$total_loggues" -v a="$total_agents" 'BEGIN { printf "%.1f", (a > 0 ? l * 100 / a : 0) }')
perf="'groupes_total'=${nb_analyses};;;0 'indisponibles'=${nb_muets};;;0 'degrades'=${nb_degrades};;;0 'coupes'=${nb_coupes};;;0 'agents_total'=${total_agents};;;0 'agents_connectes'=${total_loggues};;;0 'taux_pire_groupe'=${pire_taux}%;${seuil_warning};${seuil_critical};0;100 'taux_connectes'=${taux_global}%;;;0;100"

if (( pire == STATE_CRITICAL )); then
    alerter "$STATE_CRITICAL" "${nb_coupes}/${nb_analyses} groupe(s) avec au moins ${seuil_critical}% d'agents non connectés -> ${detail_muets}${detail_degrades% / } | ${perf}"
elif (( pire == STATE_WARNING )); then
    alerter "$STATE_WARNING" "${nb_degrades}/${nb_analyses} groupe(s) avec au moins ${seuil_warning}% d'agents non connectés -> ${detail_degrades% / } | ${perf}"
else
    echo "OK - ${nb_analyses} groupe(s) d'appels, ${total_loggues}/${total_agents} agent(s) connecté(s) (${taux_global}%)$( [[ -n "$pire_groupe" ]] && echo ", pire groupe ${pire_groupe} à ${pire_taux}% d absents") | ${perf}"
    exit $STATE_OK
fi
