#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_mobile_carte_sim.sh
# Description : Stock de cartes SIM Sewan : combien sont affectées et combien
#               restent disponibles pour équiper une nouvelle ligne. Une flotte
#               sans SIM de rechange fait attendre une commande le jour où un
#               magasin en casse une.
#               resource.getSummary expose sept catégories, mais une seule est
#               alimentée sur ce contrat — vérifié le 2026-09-12 jusqu'au niveau
#               du site, y compris sur un site qui possède 20 postes et une borne
#               DECT. Les six autres sont relevées et comptées, jamais surveillées :
#               les désigner avec -k ne produirait qu'un CRITICAL permanent. Le
#               matériel téléphonique relève de check_sewan_stock.sh, qui lit
#               l'autre domaine de l'API (stockResource).
# Date        : 2026-12-22
# Version     : 1.10
# Usage       : ./check_sewan_mobile_carte_sim.sh [-o <organizationId>] [-C <conf>] [-k <categorie>] [-w <n>] [-c <n>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Inventaire complet de l'organisation par défaut :
#   ./check_sewan_mobile_carte_sim.sh
#
#   Alerte quand il reste moins de 5 téléphones disponibles en stock :
#   ./check_sewan_mobile_carte_sim.sh -k phones -w 5 -c 2
#
#   Catégories disponibles : simCards, internalNumbers, terminalsAndDECTs,
#   landlinePhones, phoneAccessories, phones, routers
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_mobile_carte_sim.sh -o $_HOSTSEWANORGID$ -k $ARG1$ -w $ARG2$ -c $ARG3$
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly TIMEOUT_DEFAUT=25
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3
# Seule categorie alimentee par getSummary sur ce contrat : les six autres restent a
# zero quel que soit le perimetre, les designer ne produirait qu un CRITICAL permanent.
readonly CATEGORIE_DEFAUT="simCards"
readonly SEUIL_W_DEFAUT=20
readonly SEUIL_C_DEFAUT=5


afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-k <categorie>] [-w <n>] [-c <n>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -s  Superviser un site plutôt que l'organisation (UUID du site)"
    echo "  -k  Catégorie surveillée pour le stock disponible (défaut: ${CATEGORIE_DEFAUT})"
    echo "      Catégories : simCards, internalNumbers, terminalsAndDECTs, landlinePhones,"
    echo "      phoneAccessories, phones, routers"
    echo "  -w  Stock disponible sous lequel remonter WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Stock disponible sous lequel remonter CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Catégories : simCards, internalNumbers, terminalsAndDECTs, landlinePhones,"
    echo "             phoneAccessories, phones, routers"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Inventaire relevé, stock suffisant"
    echo "  1 = WARNING  Stock disponible de la catégorie -k sous le seuil -w"
    echo "  2 = CRITICAL Stock disponible de la catégorie -k sous le seuil -c"
    echo "  3 = UNKNOWN  API injoignable, accès refusé, catégorie inconnue"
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
categorie="$CATEGORIE_DEFAUT"
seuil_warning="$SEUIL_W_DEFAUT"
seuil_critical="$SEUIL_C_DEFAUT"

while getopts "o:C:s:k:w:c:t:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        s) site="$OPTARG" ;;
        k) categorie="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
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

# mobileLines est absent de la sélection : Sewan le calcule en erreur (« mobileLineId :
# Input should be a valid UUID ») et l'erreur annule tout le résumé. Les lignes mobiles
# relèvent de check_sewan_mobile.
readonly REQUETE_GQL='query($owner: OwnerInput!) {
  resource {
    getSummary(owner: $owner) {
      communication {
        simCards { available assigned total }
        internalNumbers { available assigned total }
        terminalsAndDECTs { available assigned total }
        landlinePhones { available assigned total }
      }
      # mobileLines est declare par le schema mais son resolveur echoue chez Sewan
      # ("Validation error for mobileLineId : Input should be a valid UUID") : il rend
      # null et fait echouer toute la sonde. Les lignes mobiles sont couvertes par
      # check_sewan_mobile.sh, qui les lit par un autre chemin.
      material {
        phoneAccessories { available assigned total }
        phones { available assigned total }
        routers { available assigned total }
      }
    }
  }
}'

if [[ -n "$site" ]]; then
    vars=$(jq -nc --arg id "$site" '{owner:{id:$id, type:"site"}}')
    perimetre="site ${site}"
else
    vars=$(jq -nc --arg id "$organisation" '{owner:{id:$id, type:"organization"}}')
    perimetre="organisation"
fi

if ! appel_graphql "$REQUETE_GQL" "$vars"; then
    echo "UNKNOWN - ${ERREUR_GQL}"
    exit $STATE_UNKNOWN
fi

if ! echo "$REPONSE_GQL" | jq -e '.data.resource.getSummary' &>/dev/null; then
    echo "UNKNOWN - Réponse API Sewan illisible (getSummary absent) — schéma modifié ?"
    exit $STATE_UNKNOWN
fi

# Les deux familles sont aplaties en une seule table : l'appelant raisonne par
# catégorie, pas par le découpage communication/material de l'API.
# Les categories renvoyees par l API sont des identifiants techniques anglais :
# "simCards 1834/1891" ne dit pas ce qui est compte ni dans quel sens.
libelle_categorie() {
    case "$1" in
        simCards)          echo "carte(s) SIM" ;;
        internalNumbers)   echo "numéro(s) interne(s)" ;;
        terminalsAndDECTs) echo "terminal(aux) et DECT" ;;
        landlinePhones)    echo "poste(s) fixe(s)" ;;
        mobileLines)       echo "ligne(s) mobile(s)" ;;
        phoneAccessories)  echo "accessoire(s) téléphonie" ;;
        phones)            echo "téléphone(s)" ;;
        routers)           echo "routeur(s)" ;;
        *)                 echo "$1" ;;
    esac
}

metrique_categorie() {
    case "$1" in
        simCards)          echo "cartes_sim" ;;
        internalNumbers)   echo "numeros_internes" ;;
        terminalsAndDECTs) echo "terminaux_dect" ;;
        landlinePhones)    echo "postes_fixes" ;;
        mobileLines)       echo "lignes_mobiles" ;;
        phoneAccessories)  echo "accessoires" ;;
        phones)            echo "telephones" ;;
        routers)           echo "routeurs" ;;
        *)                 echo "${1// /_}" ;;
    esac
}

resume=$(echo "$REPONSE_GQL" | jq -r '
    (.data.resource.getSummary.communication // {}) * (.data.resource.getSummary.material // {})
    | to_entries[]
    | select(.value != null)
    | [ .key, (.value.available // 0), (.value.assigned // 0), (.value.total // 0) ]
    | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)

if [[ -z "$resume" ]]; then
    echo "UNKNOWN - Aucun résumé de ressources retourné pour ce périmètre"
    exit $STATE_UNKNOWN
fi

perf=""
dispo_categorie=""
affecte_categorie=0
total_categorie=0
categories_vides=0

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r cle dispo affecte total; do
    [[ -z "$cle" ]] && continue
    for v in dispo affecte total; do
        [[ "${!v}" =~ ^[0-9]+$ ]] || printf -v "$v" '%s' 0
    done
    (( total == 0 )) && (( categories_vides++ ))
    # Seule la categorie surveillee produit des metriques : les six autres sont vides
    # sur ce contrat et n ecriraient que des zeros dans les RRD. Une categorie vide
    # reste relevee si elle est celle surveillee : vide n est pas inconnue.
    [[ "$cle" != "$categorie" ]] && continue
    dispo_categorie="$dispo"
    affecte_categorie="$affecte"
    total_categorie="$total"
    metrique=$(metrique_categorie "$cle")
    perf="'${metrique}_disponible'=${dispo};${seuil_warning};${seuil_critical};0"
    perf+=" '${metrique}_affecte'=${affecte};;;0 '${metrique}_total'=${total};;;0"
done <<< "$resume"

if [[ -n "$categorie" ]]; then
    if [[ -z "$dispo_categorie" ]]; then
        echo "UNKNOWN - Catégorie inconnue ou absente de la réponse : ${categorie}"
        exit $STATE_UNKNOWN
    fi
    if [[ "$seuil_critical" =~ ^[0-9]+$ ]] && (( dispo_categorie <= seuil_critical )); then
        echo "CRITICAL - Stock épuisé en $(libelle_categorie "$categorie") : ${dispo_categorie} disponible(s), plancher ${seuil_critical} | ${perf}"
        exit $STATE_CRITICAL
    fi
    if [[ "$seuil_warning" =~ ^[0-9]+$ ]] && (( dispo_categorie <= seuil_warning )); then
        echo "WARNING - Stock bas en $(libelle_categorie "$categorie") : ${dispo_categorie} disponible(s), seuil ${seuil_warning} | ${perf}"
        exit $STATE_WARNING
    fi
fi

# Verifie le 2026-09-12 jusqu au niveau du site : getSummary ne compte que les cartes
# SIM chez le client, y compris sur un site qui possede 20 postes et une borne DECT.
# Le materiel telephonique vit dans stockResource, lu par check_sewan_stock.sh.
mention_vides=""
(( categories_vides > 0 )) && mention_vides=" [${categories_vides} catégorie(s) sans ressource]"
echo "OK - affectation ${affecte_categorie}/${total_categorie}, stock ${dispo_categorie}${mention_vides}| ${perf}"
exit $STATE_OK
