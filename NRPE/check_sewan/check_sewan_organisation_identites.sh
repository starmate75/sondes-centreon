#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_organisation_identites.sh
# Description : Comptes de l'annuaire Sewan, ventilés par type. Une « identité » n'est
#               pas forcément une personne : USER est créé automatiquement par ligne ou
#               par équipement (« User Line - +33600000000 »), RESOURCE est un compte de
#               fonction (accueil, routeur 4G), et seul SSO désigne quelqu'un qui se
#               connecte au portail. Chez le client : 1 940 / 143 / 42.
#               L'absence d'adresse de courriel n'est auditée que sur les types censés
#               recevoir quelque chose (SSO par défaut, -T pour élargir) : un compte
#               sans courriel ne reçoit ni notification de messagerie vocale ni lien
#               d'activation, mais un compte de ligne n'en a jamais eu et n'en aura
#               jamais. Les auditer tous revenait à alerter en permanence sur 2 083
#               comptes techniques, ce qui masquait le seul signal utile : un
#               utilisateur du portail qui ne reçoit rien.
#               Lit par défaut l'instantané horaire de collecte_sewan_organisation.sh :
#               interrogée en direct à chaque contrôle, elle approchait ou dépassait les
#               60 s au bout desquels le moteur Centreon coupe un check. -L interroge
#               l'API en direct.
# Date        : 2026-12-22
# Version     : 1.9
# Usage       : ./check_sewan_organisation_identites.sh [-o <organizationId>] [-C <conf>] [-p <pages>] [-w <n>] [-c <n>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Identités de l'organisation par défaut :
#   ./check_sewan_organisation_identites.sh
#
#   Parc important : relever le plafond de pages :
#   ./check_sewan_organisation_identites.sh -p 50
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_organisation_identites.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly TIMEOUT_DEFAUT=25
readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
# Le collecteur passe toutes les heures : 90 min laissent passer une collecte manquée.
readonly FRAICHEUR_DEFAUT=90
# 500 par page : la plus grosse filiale (381 identités) tient en une requête, le service
# des identités répondant lentement dès qu'on multiplie les appels.
readonly LIMITE_PAGE=500
readonly MAX_DETAIL=15
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3
readonly PARALLELISME_DEFAUT=8
# Le manque de courriel n a de sens que sur les comptes censes recevoir quelque chose.
# USER et RESOURCE sont crees automatiquement par ligne ou par equipement : ils n en ont
# jamais, et les compter revenait a alerter sur 2 083 comptes techniques a chaque controle.
readonly TYPES_AUDITES_DEFAUT="SSO"
readonly SEUIL_W_DEFAUT=1
readonly SEUIL_C_DEFAUT=5
readonly TAILLE_LOT=20
readonly PLAFOND_PAGES_DEFAUT=20

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-p <pages>] [-w <n>] [-c <n>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -p  Plafond de pages rapatriées (défaut: ${PLAFOND_PAGES_DEFAUT})"
    echo "  -T  Types audités pour le courriel, séparés par des virgules, ou TOUS"
    echo "      (défaut: ${TYPES_AUDITES_DEFAUT} ; valeurs : USER, RESOURCE, SSO)"
    echo "  -w  Identités auditées sans courriel -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Identités auditées sans courriel -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -P  Organisations interrogées en parallèle (défaut: ${PARALLELISME_DEFAUT})"
    echo "  -d  Répertoire de l'instantané de collecte_sewan_organisation.sh (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -F  Âge maximal de l'instantané en minutes (défaut: ${FRAICHEUR_DEFAUT})"
    echo "  -L  Interroger l'API en direct au lieu de l'instantané (recette manuelle)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Toutes les identités ont une adresse de courriel"
    echo "  1 = WARNING  Identités sans courriel au-dessus du seuil -w"
    echo "  2 = CRITICAL Identités sans courriel au-dessus du seuil -c"
    echo "  3 = UNKNOWN  API injoignable, accès refusé, ou aucune identité"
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
parallelisme="$PARALLELISME_DEFAUT"
organisation=""
timeout_api="$TIMEOUT_DEFAUT"
types_audites="$TYPES_AUDITES_DEFAUT"
seuil_warning="$SEUIL_W_DEFAUT"
seuil_critical="$SEUIL_C_DEFAUT"
plafond_pages="$PLAFOND_PAGES_DEFAUT"

rep_cache="$REP_CACHE_DEFAUT"
fraicheur_max="$FRAICHEUR_DEFAUT"
direct=0
while getopts "d:F:LT:o:C:w:c:p:P:t:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        T) types_audites="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        p) plafond_pages="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        P) parallelisme="$OPTARG" ;;
        d) rep_cache="${OPTARG%/}" ;;
        F) fraicheur_max="$OPTARG" ;;
        L) direct=1 ;;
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

readonly REQ_IDENTITES='query($org: ID, $p: Pagination) {
  identity {
    getIdentities(organizationId: $org, pagination: $p) {
      edges { id displayName email type createdAt site { name } }
      pageInfo { count nbPage page }
    }
  }
}'

# ── Organisations couvertes : la racine et ses sous-organisations ──────────
# L'API ne remonte pas les identités des sous-organisations sur leur racine : sur un
# revendeur la racine renvoie zéro et tout le parc est porté par les filiales.
readonly REQ_FILIALES='query($id: ID!, $p: Pagination) {
  organization {
    getOrganizations(parentOrganizationId: $id, pagination: $p) {
      edges { id }
      pageInfo { nbPage }
    }
  }
}'

travail=$(mktemp -d "${TMPDIR:-/tmp}/sewan_identites.XXXXXX") || { echo "UNKNOWN - Répertoire de travail non créable"; exit $STATE_UNKNOWN; }
trap 'rm -rf "$travail"' EXIT

# Contrôle de l'instantané : présent, et plus récent que -F
fichier_cache="${rep_cache}/${organisation}_organisation.json"
if (( direct == 0 )); then
    if [[ ! -r "$fichier_cache" ]]; then
        echo "UNKNOWN - Instantané absent : ${fichier_cache} — lancer collecte_sewan_organisation.sh -o ${organisation}"
        exit $STATE_UNKNOWN
    fi
    epoch_collecte=$(jq -r '.collecte.epoch // 0' "$fichier_cache" 2>/dev/null)
    [[ "$epoch_collecte" =~ ^[0-9]+$ ]] || epoch_collecte=0
    age_min=$(( ( $(date +%s) - epoch_collecte ) / 60 ))
    if (( age_min > fraicheur_max )); then
        echo "UNKNOWN - Instantané périmé : ${age_min} min (max ${fraicheur_max}) — le collecteur ne tourne plus ?"
        exit $STATE_UNKNOWN
    fi
fi

if (( direct == 1 )); then
echo "$organisation" > "${travail}/organisations.txt"
page=1
nb_pages=1
while (( page <= nb_pages )); do
    vars=$(jq -nc --arg id "$organisation" --argjson page "$page" '{id:$id, p:{page:$page, limit:100}}')
    appel_graphql "$REQ_FILIALES" "$vars" || break
    echo "$REPONSE_GQL" | jq -r '.data.organization.getOrganizations.edges[]?.id // empty' >> "${travail}/organisations.txt"
    nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.organization.getOrganizations.pageInfo.nbPage // 1' 2>/dev/null)
    [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
    (( page++ ))
done
nb_organisations=$(grep -c . "${travail}/organisations.txt")

# Relève les identités d'une organisation dans un fichier NDJSON ; un échec est consigné sans interrompre les autres
collecter_organisation() {
    local org="$1" rang="$2" page=1 nb_pages=1 vars
    while (( page <= nb_pages && page <= plafond_pages )); do
        vars=$(jq -nc --arg org "$org" --argjson page "$page" --argjson limit "$LIMITE_PAGE" \
            '{org:$org, p:{page:$page, limit:$limit}}')
        if ! appel_graphql "$REQ_IDENTITES" "$vars"; then
            echo "$ERREUR_GQL" > "${travail}/erreur_${rang}"
            return
        fi
        (( page == 1 )) && echo "$REPONSE_GQL" | jq -r '.data.identity.getIdentities.pageInfo.count // 0' > "${travail}/compte_${rang}" 2>/dev/null
        echo "$REPONSE_GQL" | jq -c '(.data.identity.getIdentities.edges // [])[]' >> "${travail}/resultat_${rang}.ndjson" 2>/dev/null
        nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.identity.getIdentities.pageInfo.nbPage // 1' 2>/dev/null)
        [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
        (( page++ ))
    done
}

actifs=0
rang=0
while read -r org; do
    collecter_organisation "$org" "$rang" &
    (( actifs++ ))
    if (( actifs >= parallelisme )); then
        wait -n
        (( actifs-- ))
    fi
    (( rang++ ))
done < "${travail}/organisations.txt"
wait

nb_orgs_ko=$(find "$travail" -maxdepth 1 -name 'erreur_*' | wc -l)
message_ko=""
(( nb_orgs_ko > 0 )) && message_ko=$(cat "$(find "$travail" -maxdepth 1 -name 'erreur_*' -print -quit)")
else
    nb_organisations=$(jq -r '.collecte.organisations // 0' "$fichier_cache")
    nb_orgs_ko=$(jq -r '.identites.erreurs // 0' "$fichier_cache")
    message_ko=$(jq -r '.identites.message // ""' "$fichier_cache")
    [[ "$nb_organisations" =~ ^[0-9]+$ ]] || nb_organisations=0
    [[ "$nb_orgs_ko" =~ ^[0-9]+$ ]] || nb_orgs_ko=0
    jq -c '.identites.lignes[]' "$fichier_cache" > "${travail}/resultat_0.ndjson"
    jq -r '.identites.declarees // 0' "$fichier_cache" > "${travail}/compte_0"
fi

# Une filiale aux droits restreints ne bloque pas le relevé, elle est signalée ;
# un refus sur toutes les organisations reste un UNKNOWN.
if (( nb_orgs_ko == nb_organisations )); then
    echo "UNKNOWN - ${message_ko}"
    exit $STATE_UNKNOWN
fi
perimetre="${nb_organisations} organisation(s)"
(( nb_orgs_ko > 0 )) && perimetre+=", ${nb_orgs_ko} illisible(s)"

identites="${travail}/identites.ndjson"
cat "${travail}"/resultat_*.ndjson > "$identites" 2>/dev/null
total_declare=$(cat "${travail}"/compte_* 2>/dev/null | awk '{ s += $1 } END { print s + 0 }')

# Une identité sans adresse de courriel ne reçoit ni notification de messagerie
# vocale, ni lien d'activation : le compte existe, il est simplement muet.
nb_lus=0; nb_sans_courriel=0; nb_sans_site=0; nb_audites=0; nb_sans_courriel_total=0
declare -A par_type
detail=""; nb_aff=0

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r id nom courriel type site; do
    [[ -z "$id" ]] && continue
    (( nb_lus++ ))
    par_type["${type:-INCONNU}"]=$(( ${par_type["${type:-INCONNU}"]:-0} + 1 ))
    [[ -z "$site" ]] && (( nb_sans_site++ ))
    [[ -z "$courriel" ]] && (( nb_sans_courriel_total++ ))
    if [[ "$types_audites" == "TOUS" || ",${types_audites}," == *",${type},"* ]]; then
        (( nb_audites++ ))
        if [[ -z "$courriel" ]]; then
            (( nb_sans_courriel++ ))
            (( nb_aff < MAX_DETAIL )) && { detail+="${nom:-$id}${site:+@${site}} / "; (( nb_aff++ )); }
        fi
    fi
done < <(jq -r '
    [ .id, (.displayName // ""), (.email // ""), (.type // ""), (.site.name // "") ]
    | map(if . == null then "" else tostring end) | join("\u001f")' "$identites" 2>/dev/null)

if (( nb_lus == 0 )); then
    echo "UNKNOWN - Aucune identité retournée pour l'organisation ${etiquette_org} (${perimetre})"
    exit $STATE_UNKNOWN
fi

(( nb_sans_courriel > nb_aff )) && detail+="(+$(( nb_sans_courriel - nb_aff )) autres) / "
# USER = compte cree par ligne ou par equipement, RESOURCE = compte de fonction
# (accueil, routeur 4G), SSO = personne reelle qui se connecte au portail. Chez
# le client la quasi-totalite sont des comptes techniques, d ou l absence de courriel.
libelle_type_identite() {
    case "$1" in
        USER)     echo "compte(s) de ligne" ;;
        RESOURCE) echo "compte(s) de fonction" ;;
        SSO)      echo "utilisateur(s) du portail" ;;
        *)        echo "$1" ;;
    esac
}
metrique_type_identite() {
    case "$1" in
        USER)     echo "comptes_de_ligne" ;;
        RESOURCE) echo "comptes_de_fonction" ;;
        SSO)      echo "utilisateurs_portail" ;;
        *)        echo "type_${1// /_}" ;;
    esac
}

ventilation=""
perf_types=""
for type in USER RESOURCE SSO $(printf '%s\n' "${!par_type[@]}" | grep -vxE 'USER|RESOURCE|SSO' | sort); do
    [[ -z "${par_type[$type]:-}" ]] && continue
    ventilation+="${par_type[$type]} $(libelle_type_identite "$type"), "
    perf_types+=" '$(metrique_type_identite "$type")'=${par_type[$type]};;;0"
done
ventilation="${ventilation%, }"

perf="'identites'=${nb_lus};;;0 'identites_declarees'=${total_declare};;;0 'auditees'=${nb_audites};;;0 'auditees_sans_courriel'=${nb_sans_courriel};${seuil_warning};${seuil_critical};0 'sans_courriel_tous_types'=${nb_sans_courriel_total};;;0 'sans_site'=${nb_sans_site};;;0${perf_types}"

if (( nb_sans_courriel >= seuil_critical )); then
    echo "CRITICAL - ${nb_sans_courriel}/${nb_audites} identité(s) ${types_audites} sans adresse de courriel sur ${perimetre} -> ${detail% / } | ${perf}"
    exit $STATE_CRITICAL
elif (( nb_sans_courriel >= seuil_warning )); then
    echo "WARNING - ${nb_sans_courriel}/${nb_audites} identité(s) ${types_audites} sans adresse de courriel sur ${perimetre} -> ${detail% / } | ${perf}"
    exit $STATE_WARNING
fi
echo "OK - ${nb_lus} identité(s) sur ${perimetre} -> ${ventilation} ; les ${nb_audites} identité(s) ${types_audites} ont toutes une adresse de courriel | ${perf}"
exit $STATE_OK
