#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_organisation_audit.sh
# Description : Journal d'audit Sewan : volume de modifications de configuration sur une
#               fenêtre glissante, ventilé par acteur. Sert de détecteur de churn —
#               une rafale de changements un dimanche soir, ou un acteur inattendu,
#               se voit avant que l'incident n'arrive. Les événements de suppression
#               sont comptés à part.
# Date        : 2026-12-22
# Version     : 1.3
# Usage       : ./check_sewan_organisation_audit.sh [-o <organizationId>] [-C <conf>] [-m <minutes>] [-e <motif>] [-a <motif>] [-w <n>] [-c <n>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Modifications des dernières 24 heures :
#   ./check_sewan_organisation_audit.sh
#
#   Uniquement les suppressions de la dernière heure :
#   ./check_sewan_organisation_audit.sh -m 60 -e 'delete|remove' -w 1 -c 3
#
#   Surveiller un compte de service précis :
#   ./check_sewan_organisation_audit.sh -a 'integration@'
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_organisation_audit.sh -o $_HOSTSEWANORGID$ -m $ARG1$ -w $ARG2$ -c $ARG3$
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
readonly SEUIL_W_DEFAUT=50
readonly SEUIL_C_DEFAUT=200
# Le volume seul ne dit pas grand-chose : sur 7 jours reels, 95 evenements dont 46 emis
# par provider_admin, l administrateur de Sewan, pour des mouvements de stock. Les seuils
# de volume ne se declencheraient donc que sur l activite de l operateur. Les evenements
# qui comptent vraiment sont rares et se noient dedans : creation d un compte d API,
# attribution de roles, suppression. Ils sont signales des la premiere occurrence.
readonly MOTIF_SENSIBLE_DEFAUT='serviceAccount|RolesAssigned|[Dd]elet|[Rr]emov|[Tt]erminat'
readonly TAILLE_LOT=20
readonly FENETRE_DEFAUT=1440
readonly PLAFOND_PAGES_DEFAUT=20

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-m <minutes>] [-e <motif>] [-a <motif>] [-w <n>] [-c <n>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -m  Fenêtre d'observation en minutes (défaut: ${FENETRE_DEFAUT})"
    echo "  -e  Motif ERE sur le nom d'événement (défaut: tous)"
    echo "  -a  Motif ERE sur le login de l'acteur (défaut: tous)"
    echo "  -S  Motif ERE des événements sensibles, signalés dès la première occurrence"
    echo "      (défaut: ${MOTIF_SENSIBLE_DEFAUT}) ; -S '' pour ne surveiller que le volume"
    echo "  -p  Plafond de pages rapatriées (défaut: ${PLAFOND_PAGES_DEFAUT})"
    echo "  -w  Nombre d'événements retenus -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Nombre d'événements retenus -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Volume de modifications sous le seuil -w"
    echo "  1 = WARNING  Volume de modifications au-dessus du seuil -w"
    echo "  2 = CRITICAL Volume de modifications au-dessus du seuil -c"
    echo "  3 = UNKNOWN  API injoignable ou accès refusé"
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
fenetre_min="$FENETRE_DEFAUT"
plafond_pages="$PLAFOND_PAGES_DEFAUT"
motif_evenement=""
motif_acteur=""
motif_sensible="$MOTIF_SENSIBLE_DEFAUT"

while getopts "S:o:C:w:c:m:e:a:p:t:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        m) fenetre_min="$OPTARG" ;;
        e) motif_evenement="$OPTARG" ;;
        a) motif_acteur="$OPTARG" ;;
        S) motif_sensible="$OPTARG" ;;
        p) plafond_pages="$OPTARG" ;;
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

date_fin=$(date -u "+%Y-%m-%dT%H:%M:%SZ")
date_debut=$(date -u -d "${fenetre_min} minutes ago" "+%Y-%m-%dT%H:%M:%SZ")

readonly REQ_AUDIT='query($p: AuditLogsEventsListInput!, $pg: Pagination) {
  auditLogs {
    getAuditLogsEventsList(payload: $p, pagination: $pg) {
      count
      data {
        eventName eventDate eventEmitter updatedFields
        actor { login }
        entity { name }
      }
    }
  }
}'

evenements=$(mktemp) || { echo "UNKNOWN - Fichier temporaire non créable"; exit $STATE_UNKNOWN; }
trap 'rm -f "$evenements"' EXIT

# La pagination est plafonnée : la sonde compte et qualifie, elle n'archive pas.
# Au-delà du plafond le compteur global fait foi, seul l'échantillon est tronqué.
page=1
total_declare=0
while (( page <= plafond_pages )); do
    vars=$(jq -nc --arg org "$organisation" --arg debut "$date_debut" --arg fin "$date_fin" \
        --argjson page "$page" --argjson limit "$LIMITE_PAGE" \
        '{p:{targetId:$org, recursive:true, startDate:$debut, endDate:$fin, includeDetails:true},
          pg:{page:$page, limit:$limit}}')
    if ! appel_graphql "$REQ_AUDIT" "$vars"; then
        echo "UNKNOWN - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi
    (( page == 1 )) && total_declare=$(echo "$REPONSE_GQL" | jq -r '.data.auditLogs.getAuditLogsEventsList.count // 0' 2>/dev/null)
    nb_lus=$(echo "$REPONSE_GQL" | jq -r '(.data.auditLogs.getAuditLogsEventsList.data // []) | length' 2>/dev/null)
    [[ "$nb_lus" =~ ^[0-9]+$ ]] || nb_lus=0
    echo "$REPONSE_GQL" | jq -c '(.data.auditLogs.getAuditLogsEventsList.data // [])[]' >> "$evenements" 2>/dev/null
    (( nb_lus < LIMITE_PAGE )) && break
    (( page++ ))
done

[[ "$total_declare" =~ ^[0-9]+$ ]] || total_declare=0

# Le filtre porte sur le nom d'événement : c'est lui qui distingue une lecture
# d'une suppression. Sans -e, tout ce qui a modifié la configuration est compté.
nb_retenus=0; nb_suppressions=0; nb_sensibles=0
detail_sensible=""
detail=""; nb_aff=0
declare -A par_acteur

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r evenement acteur entite emetteur horodatage; do
    [[ -z "$evenement" ]] && continue
    [[ -n "$motif_evenement" ]] && [[ ! "$evenement" =~ $motif_evenement ]] && continue
    [[ -n "$motif_acteur" ]] && [[ ! "$acteur" =~ $motif_acteur ]] && continue
    (( nb_retenus++ ))
    [[ "$evenement" =~ (delete|remove|suppress|terminate) ]] && (( nb_suppressions++ ))
    if [[ -n "$motif_sensible" && "$evenement" =~ $motif_sensible ]]; then
        (( nb_sensibles++ ))
        (( nb_sensibles <= MAX_DETAIL )) && detail_sensible+="${horodatage:0:16} ${evenement} par ${acteur} sur ${entite} / "
    fi
    par_acteur["$acteur"]=$(( ${par_acteur["$acteur"]:-0} + 1 ))
    (( nb_aff < MAX_DETAIL )) && { detail+="${horodatage:0:16} ${acteur} ${evenement} (${entite}) / "; (( nb_aff++ )); }
done < <(jq -r '
    [ (.eventName // "?"), (.actor.login // "acteur inconnu"), (.entity.name // "?"),
      (.eventEmitter // ""), (.eventDate // "") ]
    | map(if . == null then "" else tostring end) | join("\u001f")' "$evenements" 2>/dev/null)

(( nb_retenus > nb_aff )) && detail+="(+$(( nb_retenus - nb_aff )) autres) / "

acteurs_distincts=${#par_acteur[@]}
perf="'evenements'=${nb_retenus};${seuil_warning};${seuil_critical};0 'evenements_declares'=${total_declare};;;0 'sensibles'=${nb_sensibles};1;;0 'suppressions'=${nb_suppressions};;;0 'acteurs'=${acteurs_distincts};;;0"
fenetre_txt="${fenetre_min} min"

if (( nb_sensibles > 0 )); then
    echo "WARNING - ${nb_sensibles} événement(s) sensible(s) sur ${fenetre_txt} -> ${detail_sensible% / } | ${perf}"
    exit $STATE_WARNING
fi
if (( nb_retenus >= seuil_critical )); then
    echo "CRITICAL - ${nb_retenus} modification(s) de configuration sur ${fenetre_txt} par ${acteurs_distincts} acteur(s) -> ${detail% / } | ${perf}"
    exit $STATE_CRITICAL
elif (( nb_retenus >= seuil_warning )); then
    echo "WARNING - ${nb_retenus} modification(s) de configuration sur ${fenetre_txt} par ${acteurs_distincts} acteur(s) -> ${detail% / } | ${perf}"
    exit $STATE_WARNING
fi
echo "OK - ${nb_retenus} modification(s) de configuration sur ${fenetre_txt} (${nb_suppressions} suppression(s), ${acteurs_distincts} acteur(s)) | ${perf}"
exit $STATE_OK
