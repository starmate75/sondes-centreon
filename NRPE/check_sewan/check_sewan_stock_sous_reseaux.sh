#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_stock_sous_reseaux.sh
# Description : État des sous-réseaux IP publics Sewan. Un sous-réseau passé en
#               quarantaine — après résiliation d'un lien, par exemple — reste visible
#               dans les configurations mais ne route plus, et rien ne le signale.
#               IpAddressesQuery n'expose effectivement aucune énumération, mais le
#               stock les liste tous : listStockResources(resourceType:"ipSubnet") rend
#               des identifiants directement exploitables par getSingleSubnet, et porte
#               déjà le statut (vérifié le 2026-09-12 : 9 252 sous-réseaux chez le client,
#               dont 3 en quarantaine). La sonde découvre donc seule son périmètre et ne
#               demande le détail que des sous-réseaux en quarantaine ; -s reste
#               disponible pour se restreindre à quelques identifiants.
# Date        : 2026-12-22
# Version     : 1.5
# Usage       : ./check_sewan_stock_sous_reseaux.sh [-o <organizationId>] [-C <conf>] -s <uuid>[,<uuid>...] [-w <n>] [-c <n>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Un sous-réseau :
#   ./check_sewan_stock_sous_reseaux.sh -s 3f2a...
#
#   Plusieurs sous-réseaux en une requête :
#   ./check_sewan_stock_sous_reseaux.sh -s 3f2a...,7b91...,c04d...
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_stock_sous_reseaux.sh -o $_HOSTSEWANORGID$ -s $_HOSTSEWANSUBNETS$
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
# Une seule quarantaine merite d etre vue, mais 3 sur 9 252 ne sont pas une panne :
# les deux seuils sont des parts du total, et le WARNING part de 0, donc des le premier
# sous-reseau. La comparaison se fait en virgule flottante : 3 sur 9 252 valent 0,03 %,
# qui tomberait a zero en arithmetique entiere et ne declencherait rien.
readonly SEUIL_W_DEFAUT=0
readonly SEUIL_C_DEFAUT=20
readonly TAILLE_LOT=20

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] -s <uuid>[,<uuid>...] [-w <n>] [-c <n>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -s  Identifiants de sous-réseaux, séparés par des virgules (obligatoire)"
    echo "  -w  Part en % du total en quarantaine au-delà de laquelle WARNING"
    echo "      (défaut: ${SEUIL_W_DEFAUT}, soit dès le premier sous-réseau en quarantaine)"
    echo "  -c  Part en % du total en quarantaine au-delà de laquelle CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Tous les sous-réseaux sont en service ou disponibles"
    echo "  1 = WARNING  Sous-réseaux dégradés au-dessus du seuil -w"
    echo "  2 = CRITICAL Sous-réseaux dégradés au-dessus du seuil -c"
    echo "  3 = UNKNOWN  API injoignable, accès refusé, ou -s absent"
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
liste_subnets=""

while getopts "o:C:w:c:s:t:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        s) liste_subnets="$OPTARG" ;;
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

readonly REQ_STOCK='query($org: UUID!, $p: Pagination) {
  stockResource {
    listStockResources(organizationId: $org, resourceType: ["ipSubnet"], pagination: $p) {
      edges { id identifier status }
    }
  }
}'

# Le statut est deja porte par le stock : un getSingleSubnet par sous-reseau serait
# 9 252 requetes pour la meme information. Le detail n est demande que pour la quarantaine.
nb_stock=0; nb_actifs=0; nb_disponibles=0; nb_resilies=0; nb_quarantaine_stock=0
decouverte=0
if [[ -z "$liste_subnets" ]]; then
    decouverte=1
    page=1
    while (( page <= 30 )); do
        vars=$(jq -nc --arg org "$organisation" --argjson page "$page" '{org:$org, p:{page:$page, limit:1000}}')
        if ! appel_graphql "$REQ_STOCK" "$vars"; then
            echo "UNKNOWN - ${ERREUR_GQL}"
            exit $STATE_UNKNOWN
        fi
        nb_lot=$(echo "$REPONSE_GQL" | jq -r '(.data.stockResource.listStockResources.edges // []) | length')
        [[ "$nb_lot" =~ ^[0-9]+$ ]] || nb_lot=0
        (( nb_lot == 0 )) && break
        while IFS=$'\x1f' read -r sid sstatut; do
            [[ -z "$sid" ]] && continue
            (( nb_stock++ ))
            case "$sstatut" in
                active)     (( nb_actifs++ )) ;;
                inactive)   (( nb_disponibles++ )) ;;
                terminated) (( nb_resilies++ )) ;;
                quarantine) (( nb_quarantaine_stock++ )); liste_subnets+="${sid}," ;;
            esac
        done < <(echo "$REPONSE_GQL" | jq -r '
            .data.stockResource.listStockResources.edges[]?
            | [ .id, (.status // "?") ] | map(tostring) | join("\u001f")')
        (( nb_lot < 1000 )) && break
        (( page++ ))
    done
    liste_subnets="${liste_subnets%,}"
    if (( nb_stock == 0 )); then
        echo "UNKNOWN - Aucun sous-réseau retourné par le stock pour cette organisation"
        exit $STATE_UNKNOWN
    fi
    perf_stock="'sous_reseaux'=${nb_stock};;;0 'actifs'=${nb_actifs};;;0 'disponibles'=${nb_disponibles};;;0 'resilies'=${nb_resilies};;;0 'en_quarantaine'=${nb_quarantaine_stock};;;0"
    if (( nb_quarantaine_stock == 0 )); then
        echo "OK - ${nb_stock} sous-réseau(x), aucun en quarantaine (${nb_actifs} actif(s), ${nb_disponibles} disponible(s), ${nb_resilies} résilié(s)) | ${perf_stock}"
        exit $STATE_OK
    fi
fi

IFS=',' read -ra subnets <<< "$liste_subnets"
nb_subnets=${#subnets[@]}

corps_requete=""
declarations=""
variables="{}"
rang=0
for subnet in "${subnets[@]}"; do
    subnet="${subnet// /}"
    [[ -z "$subnet" ]] && continue
    declarations+="\$p${rang}: GetSingleSubnetInput!, "
    corps_requete+="    s${rang}: getSingleSubnet(payload: \$p${rang}) { id description ipAddress ipAddresses ipVersion subnetType status statusDate quarantineDays }"$'\n'
    variables=$(jq -nc --argjson v "$variables" --arg k "p${rang}" --arg id "$subnet" '$v + {($k): {id: $id}}')
    (( rang++ ))
done

if (( rang == 0 )); then
    echo "UNKNOWN - Aucun identifiant de sous-réseau exploitable dans -s"
    exit $STATE_UNKNOWN
fi

requete="query(${declarations%, }) {
  ipAddresses {
${corps_requete}  }
}"
if ! appel_graphql "$requete" "$variables"; then
    echo "UNKNOWN - ${ERREUR_GQL}"
    exit $STATE_UNKNOWN
fi

nb_lus=0; nb_quarantaine=0; nb_termines=0; nb_libres=0; nb_utilises=0; nb_adresses=0
detail=""; nb_aff=0

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r reseau statut nb_ip type jours_quarantaine description; do
    [[ -z "$reseau" ]] && continue
    (( nb_lus++ ))
    [[ "$nb_ip" =~ ^[0-9]+$ ]] || nb_ip=0
    nb_adresses=$(( nb_adresses + nb_ip ))
    # Sewan recopie souvent le prefixe dans la description : ne pas l afficher deux fois.
    etiquette="$reseau"
    [[ -n "$description" && "$description" != "$reseau" ]] && etiquette+=" (${description})"
    case "$statut" in
        QUARANTINE)
            (( nb_quarantaine++ ))
            (( nb_aff < MAX_DETAIL )) && { detail+="${etiquette} en quarantaine${jours_quarantaine:+ ${jours_quarantaine}j} / "; (( nb_aff++ )); } ;;
        TERMINATED)
            (( nb_termines++ ))
            (( nb_aff < MAX_DETAIL )) && { detail+="${etiquette} résilié / "; (( nb_aff++ )); } ;;
        AVAILABLE) (( nb_libres++ )) ;;
        IN_USE)    (( nb_utilises++ )) ;;
    esac
done < <(echo "$REPONSE_GQL" | jq -r '
    .data.ipAddresses | to_entries[] | .value
    | select(. != null)
    | [ (.ipAddress // "?"), (.status // "?"), ((.ipAddresses // []) | length),
        (.subnetType // ""), (.quarantineDays // ""), (.description // "") ]
    | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)

if (( nb_lus == 0 )); then
    echo "UNKNOWN - Aucun des ${nb_subnets} sous-réseau(x) demandé(s) n a été retourné par l API"
    exit $STATE_UNKNOWN
fi

# En mode -s, un sous-reseau resilie est une fin de vie voulue et n est pas une anomalie :
# seule la quarantaine signale un reseau encore reference qui ne route plus.
anomalies=$nb_quarantaine
(( anomalies > nb_aff )) && detail+="(+$(( anomalies - nb_aff )) autres) / "

if (( decouverte == 1 )); then
    # nb_adresses ne couvre que les sous-reseaux detailles : la publier sur 9 252
    # laisserait croire a un total du parc.
    perf="$perf_stock"
    reference="$nb_stock"
    anomalies=$nb_quarantaine_stock
else
    perf="'sous_reseaux'=${nb_lus};;;0 'en_service'=${nb_utilises};;;0 'disponibles'=${nb_libres};;;0 'en_quarantaine'=${nb_quarantaine};;;0 'resilies'=${nb_termines};;;0 'adresses'=${nb_adresses};;;0"
    reference="$nb_lus"
fi

part=$(awk -v n="$anomalies" -v t="$reference" 'BEGIN { printf "%.2f", (t > 0 ? n * 100 / t : 0) }')
perf+=" 'taux_quarantaine'=${part}%;${seuil_warning};${seuil_critical};0;100"
verdict=$(awk -v p="$part" -v w="$seuil_warning" -v c="$seuil_critical" \
    'BEGIN { if (p > c) print "c"; else if (p > w) print "w"; else print "o" }')

if [[ "$verdict" == "c" ]]; then
    echo "CRITICAL - ${anomalies}/${reference} sous-réseau(x) en quarantaine (${part}%, seuil ${seuil_critical}%) -> ${detail% / } | ${perf}"
    exit $STATE_CRITICAL
elif [[ "$verdict" == "w" ]]; then
    echo "WARNING - ${anomalies}/${reference} sous-réseau(x) en quarantaine (${part}%) -> ${detail% / } | ${perf}"
    exit $STATE_WARNING
fi
if (( anomalies == 0 )); then
    echo "OK - ${reference} sous-réseau(x), aucun en quarantaine | ${perf}"
else
    echo "OK - ${anomalies}/${reference} sous-réseau(x) en quarantaine (${part}%), sous le seuil de ${seuil_warning}% -> ${detail% / } | ${perf}"
fi
exit $STATE_OK
