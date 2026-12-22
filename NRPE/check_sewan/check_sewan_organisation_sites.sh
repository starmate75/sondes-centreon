#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_organisation_sites.sh
# Description : Inventaire des sites d'une organisation Sewan et de leur peuplement
#               en identités. Sonde de cadrage : elle donne la taille réelle du
#               périmètre supervisé et signale un site créé mais jamais peuplé,
#               ou une chute du nombre de sites qui trahit une suppression
#               involontaire.
#               Lit par défaut l'instantané horaire de collecte_sewan_organisation.sh :
#               interrogée en direct à chaque contrôle, elle approchait ou dépassait les
#               60 s au bout desquels le moteur Centreon coupe un check. -L interroge
#               l'API en direct.
# Date        : 2026-12-22
# Version     : 1.7
# Usage       : ./check_sewan_organisation_sites.sh [-o <organizationId>] [-C <conf>] [-l <n>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Inventaire des sites de l'organisation par défaut :
#   ./check_sewan_organisation_sites.sh
#
#   Alerte si moins de 12 sites remontent :
#   ./check_sewan_organisation_sites.sh -l 12
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_organisation_sites.sh -o $_HOSTSEWANORGID$
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly TIMEOUT_DEFAUT=25
readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
# Le collecteur passe toutes les heures : 90 min laissent passer une collecte manquée.
readonly FRAICHEUR_DEFAUT=90
readonly LIMITE_PAGE=100
readonly MAX_DETAIL=15
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3
readonly PARALLELISME_DEFAUT=8
readonly VIDES_DEFAUT=0

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-l <n>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -l  Nombre de sites attendu au minimum -> WARNING en dessous"
    echo "  -v  Nombre de sites sans aucun compte rattaché -> WARNING au-dessus (défaut: ${VIDES_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -P  Organisations interrogées en parallèle (défaut: ${PARALLELISME_DEFAUT})"
    echo "  -A  Activer les alertes (par défaut la sonde est informative et reste en OK)"
    echo "  -d  Répertoire de l'instantané de collecte_sewan_organisation.sh (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -F  Âge maximal de l'instantané en minutes (défaut: ${FRAICHEUR_DEFAUT})"
    echo "  -L  Interroger l'API en direct au lieu de l'instantané (recette manuelle)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Inventaire relevé, aucun seuil franchi"
    echo "  1 = WARNING  Moins de sites qu'attendu, ou trop de sites vides"
    echo "  2 = CRITICAL Aucun site retourné alors qu'un minimum est attendu"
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
parallelisme="$PARALLELISME_DEFAUT"
organisation=""
timeout_api="$TIMEOUT_DEFAUT"
minimum_sites=""
seuil_vides="$VIDES_DEFAUT"

alertes=0
rep_cache="$REP_CACHE_DEFAUT"
fraicheur_max="$FRAICHEUR_DEFAUT"
direct=0
while getopts "d:F:LAo:C:l:v:P:t:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        l) minimum_sites="$OPTARG" ;;
        v) seuil_vides="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        P) parallelisme="$OPTARG" ;;
        A) alertes=1 ;;
        d) rep_cache="${OPTARG%/}" ;;
        F) fraicheur_max="$OPTARG" ;;
        L) direct=1 ;;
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

readonly REQUETE_GQL='query($org: ID!, $p: Pagination) {
  site {
    getSites(organizationId: $org, pagination: $p) {
      edges { id name identityCount }
      pageInfo { count nbPage page }
    }
  }
}'

# ── Organisations couvertes : la racine et ses sous-organisations ──────────
# L'API ne remonte pas les sites des sous-organisations sur leur racine : sur un
# revendeur la racine renvoie zéro et tout le parc est porté par les filiales.
readonly REQ_FILIALES='query($id: ID!, $p: Pagination) {
  organization {
    getOrganizations(parentOrganizationId: $id, pagination: $p) {
      edges { id }
      pageInfo { nbPage }
    }
  }
}'

travail=$(mktemp -d "${TMPDIR:-/tmp}/sewan_sites.XXXXXX") || { echo "UNKNOWN - Répertoire de travail non créable"; exit $STATE_UNKNOWN; }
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

# Relève les sites d'une organisation dans un fichier NDJSON ; un échec est consigné sans interrompre les autres
collecter_organisation() {
    local org="$1" rang="$2" page=1 nb_pages=1 vars
    while (( page <= nb_pages )); do
        vars=$(jq -nc --arg org "$org" --argjson page "$page" --argjson limit "$LIMITE_PAGE" \
            '{org:$org, p:{page:$page, limit:$limit}}')
        if ! appel_graphql "$REQUETE_GQL" "$vars"; then
            echo "$ERREUR_GQL" > "${travail}/erreur_${rang}"
            return
        fi
        echo "$REPONSE_GQL" | jq -c '.data.site.getSites.edges[]?' >> "${travail}/resultat_${rang}.ndjson" 2>/dev/null
        nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.site.getSites.pageInfo.nbPage // 1' 2>/dev/null)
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
    nb_orgs_ko=$(jq -r '.sites.erreurs // 0' "$fichier_cache")
    message_ko=$(jq -r '.sites.message // ""' "$fichier_cache")
    [[ "$nb_organisations" =~ ^[0-9]+$ ]] || nb_organisations=0
    [[ "$nb_orgs_ko" =~ ^[0-9]+$ ]] || nb_orgs_ko=0
    jq -c '.sites.lignes[]' "$fichier_cache" > "${travail}/resultat_0.ndjson"
fi

# Une filiale aux droits restreints ne bloque pas le relevé, elle est signalée ;
# un refus sur toutes les organisations reste un UNKNOWN.
if (( nb_orgs_ko == nb_organisations )); then
    echo "UNKNOWN - ${message_ko}"
    exit $STATE_UNKNOWN
fi
perimetre="${nb_organisations} organisation(s)"
(( nb_orgs_ko > 0 )) && perimetre+=", ${nb_orgs_ko} illisible(s)"

sites=$(cat "${travail}"/resultat_*.ndjson 2>/dev/null | jq -r '
    [ (.name // "sans nom"), (.identityCount // 0) ]
    | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)

nb_sites=0; nb_vides=0; total_identites=0
detail_vides=""; nb_aff=0

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r nom identites; do
    [[ -z "$nom" ]] && continue
    (( nb_sites++ ))
    [[ "$identites" =~ ^[0-9]+$ ]] || identites=0
    total_identites=$(( total_identites + identites ))
    if (( identites == 0 )); then
        (( nb_vides++ ))
        (( nb_aff < MAX_DETAIL )) && { detail_vides+="${nom} / "; (( nb_aff++ )); }
    fi
done <<< "$sites"

(( nb_vides > nb_aff )) && detail_vides+="(+$(( nb_vides - nb_aff )) autres) / "

if (( nb_sites == 0 )); then
    if [[ -n "$minimum_sites" ]]; then
        emettre "$STATE_CRITICAL" "Aucun site retourné pour l'organisation ${etiquette_org} (minimum attendu ${minimum_sites}) | 'sites'=0;;;0"
    fi
    echo "UNKNOWN - Aucun site retourné pour l'organisation ${etiquette_org} (${perimetre})"
    exit $STATE_UNKNOWN
fi

moyenne=$(awk -v i="$total_identites" -v s="$nb_sites" 'BEGIN { printf "%.1f", (s > 0 ? i / s : 0) }')
perf="'sites'=${nb_sites};;;0 'sites_sans_compte'=${nb_vides};;;0 'comptes'=${total_identites};;;0 'comptes_par_site'=${moyenne};;;0"

if [[ "$minimum_sites" =~ ^[0-9]+$ ]] && (( nb_sites < minimum_sites )); then
    emettre "$STATE_WARNING" "${nb_sites} site(s) alors que ${minimum_sites} sont attendus | ${perf}"
fi
if [[ "$seuil_vides" =~ ^[0-9]+$ ]] && (( nb_vides > seuil_vides )); then
    emettre "$STATE_WARNING" "${nb_vides}/${nb_sites} site(s) sans aucun compte rattaché (ni ligne, ni poste, ni utilisateur) sur ${perimetre} -> ${detail_vides% / } | ${perf}"
fi

echo "OK - ${nb_sites} site(s), ${total_identites} compte(s) rattaché(s) (${moyenne} par site) sur ${perimetre} | ${perf}"
exit $STATE_OK
