#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_stock.sh
# Description : Inventaire matériel d'une organisation Sewan (téléphones, routeurs,
#               DECT, cartes SIM...) via le stock de ressources, ventilé par
#               statut. Sonde informative par défaut : elle alimente les
#               graphes de parc. Avec -k, elle alerte sur les statuts jugés
#               anormaux (bloqué, en quarantaine, en erreur) dont les libellés
#               varient selon les produits souscrits.
# Date        : 2026-12-22
# Version     : 1.4
# Usage       : ./check_sewan_stock.sh [-o <organizationId>] [-C <conf>] [-r <type>] [-k <motif>] [-w <n>] [-c <n>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Inventaire complet de l'organisation par défaut :
#   ./check_sewan_stock.sh
#
#   Restreint aux téléphones :
#   ./check_sewan_stock.sh -r phone
#
#   Alerte dès qu'une ressource est bloquée ou en quarantaine :
#   ./check_sewan_stock.sh -k 'block|quarantine' -w 1 -c 5
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_stock.sh -o $_HOSTSEWANORGID$ -k $ARG1$ -w $ARG2$ -c $ARG3$
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly TIMEOUT_DEFAUT=25
# 1 000 est la taille qui répond le plus vite chez Sewan (1,1 s la page, contre 6,5 s à 2 000)
# et couvre en 10 requêtes un stock de près de 10 000 ressources.
readonly LIMITE_PAGE=1000
readonly MAX_DETAIL=15
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3
readonly MAX_PAGES_DEFAUT=30

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-r <type>] [-k <motif>] [-w <n>] [-c <n>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -s  Restreindre à un site (UUID)"
    echo "  -r  Restreindre à un type : phone, dectStation, dectHandset, did,"
    echo "      portability, ipSubnet, router, phrouter, sdwanbox, license"
    echo "  -k  Motif (regex, insensible à la casse) des statuts jugés anormaux"
    echo "  -w  Nombre de ressources au statut anormal -> WARNING (nécessite -k)"
    echo "  -c  Nombre de ressources au statut anormal -> CRITICAL (nécessite -k)"
    echo "  -p  Nombre maximum de pages rapatriées (défaut: ${MAX_PAGES_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Inventaire relevé, aucun statut anormal au-delà du seuil"
    echo "  1 = WARNING  Ressources au statut anormal au-dessus du seuil -w"
    echo "  2 = CRITICAL Ressources au statut anormal au-dessus du seuil -c"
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
site=""
timeout_api="$TIMEOUT_DEFAUT"
type_ressource=""
motif_anormal=""
seuil_warning=""
seuil_critical=""
max_pages="$MAX_PAGES_DEFAUT"

while getopts "o:C:s:r:k:w:c:p:t:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        s) site="$OPTARG" ;;
        r) type_ressource="$OPTARG" ;;
        k) motif_anormal="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        p) max_pages="$OPTARG" ;;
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

# Les types et statuts renvoyés par l API sont des identifiants techniques anglais.
# Recopiés tels quels, ils ne disent pas de quoi le parc est fait : 9 450 "ressources"
# dont 9 252 sous-réseaux IP se lisent comme un parc téléphonique de 9 450 appareils.
readonly ORDRE_TYPES="phone dectStation dectHandset did portability ipSubnet router phrouter sdwanbox license"
readonly ORDRE_STATUTS="active assigned inactive quarantine blocked error terminated"

libelle_type() {
    case "$1" in
        phone)       echo "poste(s) fixe(s)" ;;
        dectStation) echo "borne(s) DECT" ;;
        dectHandset) echo "combiné(s) DECT" ;;
        did)         echo "numéro(s) SDA" ;;
        portability) echo "portabilité(s)" ;;
        ipSubnet)    echo "sous-réseau(x) IP" ;;
        router)      echo "routeur(s)" ;;
        phrouter)    echo "routeur(s) téléphonie" ;;
        sdwanbox)    echo "boîtier(s) SD-WAN" ;;
        license)     echo "licence(s)" ;;
        *)           echo "$1" ;;
    esac
}

metrique_type() {
    case "$1" in
        phone)       echo "postes_fixes" ;;
        dectStation) echo "bornes_dect" ;;
        dectHandset) echo "combines_dect" ;;
        did)         echo "numeros_sda" ;;
        portability) echo "portabilites" ;;
        ipSubnet)    echo "sous_reseaux_ip" ;;
        router)      echo "routeurs" ;;
        phrouter)    echo "routeurs_telephonie" ;;
        sdwanbox)    echo "boitiers_sdwan" ;;
        license)     echo "licences" ;;
        *)           echo "type_${1// /_}" ;;
    esac
}

libelle_statut() {
    case "$1" in
        active)     echo "en service" ;;
        assigned)   echo "affecté(s)" ;;
        inactive)   echo "disponible(s)" ;;
        quarantine) echo "en quarantaine" ;;
        blocked)    echo "bloqué(s)" ;;
        error)      echo "en erreur" ;;
        terminated) echo "résilié(s)" ;;
        *)          echo "$1" ;;
    esac
}

metrique_statut() {
    case "$1" in
        active)     echo "en_service" ;;
        assigned)   echo "affectes" ;;
        inactive)   echo "disponibles" ;;
        quarantine) echo "en_quarantaine" ;;
        blocked)    echo "bloques" ;;
        error)      echo "en_erreur" ;;
        terminated) echo "resilies" ;;
        *)          echo "statut_${1// /_}" ;;
    esac
}

# Les clés connues d abord, dans l ordre déclaré, puis le reste trié : l ordre de
# parcours d un tableau associatif bash varie d une exécution à l autre, et la sortie
# Centreon changerait d ordre à chaque contrôle sans que rien n ait bougé.
cles_ordonnees() {
    local -n table=$1
    local ordre=$2 cle
    local -A vues=()
    for cle in $ordre; do
        [[ -n "${table[$cle]:-}" ]] && { echo "$cle"; vues[$cle]=1; }
    done
    for cle in "${!table[@]}"; do
        [[ -z "${vues[$cle]:-}" ]] && echo "$cle"
    done | sort
}

readonly REQUETE_GQL='query($org: UUID!, $site: UUID, $types: [String], $p: Pagination) {
  stockResource {
    listStockResources(organizationId: $org, siteId: $site, resourceType: $types, pagination: $p) {
      edges { id identifier status resourceType label }
      pageInfo { count nbPage page }
    }
  }
}'

vars_base=$(jq -nc --arg org "$organisation" --arg site "$site" --arg type "$type_ressource" '
    {org:$org}
    + (if $site == "" then {} else {site:$site} end)
    + (if $type == "" then {} else {types:[$type]} end)')

ressources=""
page=1
nb_pages=1
tronque=0

while (( page <= nb_pages )); do
    if (( page > max_pages )); then
        tronque=1
        break
    fi
    vars=$(jq -nc --argjson base "$vars_base" --argjson page "$page" --argjson limit "$LIMITE_PAGE" \
        '$base + {p:{page:$page, limit:$limit}}')
    if ! appel_graphql "$REQUETE_GQL" "$vars"; then
        echo "UNKNOWN - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi
    lot=$(echo "$REPONSE_GQL" | jq -r '
        .data.stockResource.listStockResources.edges[]?
        | [ (.resourceType // "type inconnu"), (.status // "sans statut"), (.identifier // .id // "") ]
        | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)
    [[ -n "$lot" ]] && ressources+="${lot}"$'\n'
    nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.stockResource.listStockResources.pageInfo.nbPage // 1' 2>/dev/null)
    [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
    (( page++ ))
done

declare -A par_type par_statut
nb_total=0; nb_anormales=0
detail=""; nb_aff=0

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r type statut identifiant; do
    [[ -z "$type" ]] && continue
    (( nb_total++ ))
    par_type["$type"]=$(( ${par_type["$type"]:-0} + 1 ))
    par_statut["$statut"]=$(( ${par_statut["$statut"]:-0} + 1 ))
    if [[ -n "$motif_anormal" ]] && [[ "$statut" =~ ${motif_anormal} ]]; then
        (( nb_anormales++ ))
        (( nb_aff < MAX_DETAIL )) && { detail+="${identifiant:-$type}(${statut}) / "; (( nb_aff++ )); }
    fi
done <<< "$ressources"

(( nb_anormales > nb_aff )) && detail+="(+$(( nb_anormales - nb_aff )) autres) / "

if (( nb_total == 0 )); then
    echo "UNKNOWN - Aucune ressource retournée pour ce périmètre"
    exit $STATE_UNKNOWN
fi

perf="'ressources_total'=${nb_total};;;0"
resume_types=""
while read -r cle; do
    [[ -z "$cle" ]] && continue
    perf+=" '$(metrique_type "$cle")'=${par_type[$cle]};;;0"
    resume_types+="${par_type[$cle]} $(libelle_type "$cle"), "
done < <(cles_ordonnees par_type "$ORDRE_TYPES")
resume_types="${resume_types%, }"

resume_statuts=""
while read -r cle; do
    [[ -z "$cle" ]] && continue
    perf+=" '$(metrique_statut "$cle")'=${par_statut[$cle]};;;0"
    resume_statuts+="${par_statut[$cle]} $(libelle_statut "$cle"), "
done < <(cles_ordonnees par_statut "$ORDRE_STATUTS")
resume_statuts="${resume_statuts%, }"

[[ -n "$motif_anormal" ]] && perf+=" 'statut_anormal'=${nb_anormales};${seuil_warning:-};${seuil_critical:-};0"

mention_tronque=""
(( tronque == 1 )) && mention_tronque=" [inventaire partiel : plafond de ${max_pages} pages atteint]"

if [[ -n "$motif_anormal" ]]; then
    if [[ "$seuil_critical" =~ ^[0-9]+$ ]] && (( nb_anormales >= seuil_critical )); then
        echo "CRITICAL - ${nb_anormales}/${nb_total} ressource(s) au statut anormal -> ${detail}${mention_tronque}| ${perf}"
        exit $STATE_CRITICAL
    fi
    if [[ "$seuil_warning" =~ ^[0-9]+$ ]] && (( nb_anormales >= seuil_warning )); then
        echo "WARNING - ${nb_anormales}/${nb_total} ressource(s) au statut anormal -> ${detail}${mention_tronque}| ${perf}"
        exit $STATE_WARNING
    fi
fi

echo "OK - Parc inventorié : ${resume_types} -> ${resume_statuts}${mention_tronque} | ${perf}"
exit $STATE_OK
