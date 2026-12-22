#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_stock_commandes.sh
# Description : Suivi des commandes matérielles Sewan : commandes rejetées ou invalides,
#               et commandes immobilisées dans un état de transit au-delà d'un âge
#               donné. Une commande de postes bloquée en validation ne se voit nulle
#               part avant que l'arrivant ne se retrouve sans téléphone.
# Date        : 2026-12-22
# Version     : 1.5
# Usage       : ./check_sewan_stock_commandes.sh [-o <organizationId>] [-C <conf>] [-j <jours>] [-p <pages>] [-w <n>] [-c <n>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Commandes de l'organisation par défaut :
#   ./check_sewan_stock_commandes.sh
#
#   Parc où une commande doit aboutir en une semaine :
#   ./check_sewan_stock_commandes.sh -j 7 -w 1 -c 2
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_stock_commandes.sh -o $_HOSTSEWANORGID$ -j $ARG1$ -w $ARG2$ -c $ARG3$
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
readonly AGE_MAX_DEFAUT=15
readonly PLAFOND_PAGES_DEFAUT=20

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-j <jours>] [-p <pages>] [-w <n>] [-c <n>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -j  Âge en jours au-delà duquel une commande en transit est anormale (défaut: ${AGE_MAX_DEFAUT})"
    echo "  -p  Plafond de pages rapatriées (défaut: ${PLAFOND_PAGES_DEFAUT})"
    echo "  -w  Nombre de commandes en anomalie -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Nombre de commandes en anomalie -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Aucune commande rejetée ni immobilisée"
    echo "  1 = WARNING  Commandes en anomalie au-dessus du seuil -w"
    echo "  2 = CRITICAL Commandes en anomalie au-dessus du seuil -c"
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
age_max_jours="$AGE_MAX_DEFAUT"
plafond_pages="$PLAFOND_PAGES_DEFAUT"

while getopts "o:C:w:c:j:p:t:Ah" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        j) age_max_jours="$OPTARG" ;;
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

readonly REQ_COMMANDES='query($c: UUID!, $pg: Pagination) {
  order {
    getOrderGroups(commissionnerId: $c, pagination: $pg) {
      edges {
        id ref
        recipient { name }
        lifecycle {
          status rejectionComment orderDate validationDate
          shippingDate deliveryDate rejectionDate
        }
      }
      pageInfo { count nbPage page }
    }
  }
}'

commandes=$(mktemp) || { echo "UNKNOWN - Fichier temporaire non créable"; exit $STATE_UNKNOWN; }
trap 'rm -f "$commandes"' EXIT

page=1
nb_pages=1
while (( page <= nb_pages && page <= plafond_pages )); do
    vars=$(jq -nc --arg c "$organisation" --argjson page "$page" --argjson limit "$LIMITE_PAGE" \
        '{c:$c, pg:{page:$page, limit:$limit}}')
    if ! appel_graphql "$REQ_COMMANDES" "$vars"; then
        echo "UNKNOWN - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi
    echo "$REPONSE_GQL" | jq -c '(.data.order.getOrderGroups.edges // [])[]' >> "$commandes" 2>/dev/null
    nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.order.getOrderGroups.pageInfo.nbPage // 1' 2>/dev/null)
    [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
    (( page++ ))
done

# DELIVERED est le seul état terminal réussi ; REJECTED et INVALID sont des
# échecs qui attendent une reprise humaine. Tout le reste est un état de transit
# légitime — il ne devient une anomalie qu'en vieillissant au-delà de -j jours.
maintenant=$(date +%s)
nb_total=0; nb_livrees=0; nb_rejetees=0; nb_bloquees=0; nb_en_cours=0
detail=""; nb_aff=0

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r ref statut date_commande destinataire commentaire; do
    [[ -z "$ref" ]] && continue
    (( nb_total++ ))
    case "$statut" in
        DELIVERED)
            (( nb_livrees++ )); continue ;;
        REJECTED|INVALID)
            (( nb_rejetees++ ))
            (( nb_aff < MAX_DETAIL )) && { detail+="${ref} ${statut}${commentaire:+ (${commentaire})} / "; (( nb_aff++ )); }
            continue ;;
    esac
    (( nb_en_cours++ ))
    epoch_commande=$(date -d "$date_commande" +%s 2>/dev/null) || epoch_commande=""
    [[ -z "$epoch_commande" ]] && continue
    age_jours=$(( (maintenant - epoch_commande) / 86400 ))
    if (( age_jours >= age_max_jours )); then
        (( nb_bloquees++ ))
        (( nb_aff < MAX_DETAIL )) && { detail+="${ref} ${statut} depuis ${age_jours}j (${destinataire}) / "; (( nb_aff++ )); }
    fi
done < <(jq -r '
    [ (.ref // .id // "?"), (.lifecycle.status // "?"), (.lifecycle.orderDate // ""),
      (.recipient.name // ""), (.lifecycle.rejectionComment // "") ]
    | map(if . == null then "" else tostring end) | join("\u001f")' "$commandes" 2>/dev/null)

if (( nb_total == 0 )); then
    echo "OK - Aucune commande matérielle pour l'organisation ${etiquette_org} | 'commandes'=0;;;0 'livrees'=0;;;0 'rejetees'=0;;;0 'bloquees'=0;${seuil_warning};${seuil_critical};0 'en_cours'=0;;;0"
    exit $STATE_OK
fi

anomalies=$(( nb_rejetees + nb_bloquees ))
(( anomalies > nb_aff )) && detail+="(+$(( anomalies - nb_aff )) autres) / "

perf="'commandes'=${nb_total};;;0 'livrees'=${nb_livrees};;;0 'rejetees'=${nb_rejetees};;;0 'bloquees'=${nb_bloquees};${seuil_warning};${seuil_critical};0 'en_cours'=${nb_en_cours};;;0"

if (( anomalies >= seuil_critical )); then
    echo "CRITICAL - ${anomalies} commande(s) en échec ou immobilisée(s) au-delà de ${age_max_jours}j sur ${nb_total} -> ${detail% / } | ${perf}"
    exit $STATE_CRITICAL
elif (( anomalies >= seuil_warning )); then
    echo "WARNING - ${anomalies} commande(s) en échec ou immobilisée(s) au-delà de ${age_max_jours}j sur ${nb_total} -> ${detail% / } | ${perf}"
    exit $STATE_WARNING
fi
echo "OK - ${nb_total} commande(s) dont ${nb_livrees} livrée(s) et ${nb_en_cours} en cours, aucune immobilisée au-delà de ${age_max_jours}j | ${perf}"
exit $STATE_OK
