#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_conso.sh
# Description : Coût récurrent facturé d'une organisation Sewan : dernier mois
#               clos comparé au mois qui le précède. Abonnements et usage hors
#               forfait seulement — les achats de matériel (salesType SALE) sont
#               écartés, une commande de postes ferait sinon doubler le mois sans
#               qu'aucune consommation n'ait bougé, et le matériel se suit dans
#               check_sewan_stock_commandes.sh. Le mois en cours n'est pas
#               exploitable : Sewan pose les abonnements d'un bloc en fin de mois,
#               un mois en cours affiche donc zéro puis le montant plein.
#               Sonde informative : elle rend l'écart et le détail, jamais d'alerte.
# Date        : 2026-12-22
# Version     : 2.2
# Usage       : ./check_sewan_conso.sh [-o <organizationId>] [-C <conf>] [-m <montant>] [-R] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Dernier mois clos face au précédent :
#   ./check_sewan_conso.sh
#
#   Raisonner sur le prix de revente :
#   ./check_sewan_conso.sh -R
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_conso.sh -o $_HOSTSEWANORGID$
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly TIMEOUT_DEFAUT=25
readonly STATE_OK=0
readonly STATE_UNKNOWN=3
# En dessous de ce montant, un écart en pourcentage n'a aucun sens : passer de
# 2 à 6 euros ferait +200 % sans qu'il se soit rien produit.
readonly PLANCHER_DEFAUT=20

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-m <montant>] [-R] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation ou du site (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -m  Montant plancher sous lequel aucun écart n'est commenté (défaut: ${PLANCHER_DEFAUT})"
    echo "  -R  Raisonner sur le prix de revente plutôt que sur le prix d'achat"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       toujours : la sonde est informative, elle alimente les graphes"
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
plancher="$PLANCHER_DEFAUT"
sur_revente=0

while getopts "o:C:m:Rt:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        m) plancher="$OPTARG" ;;
        R) sur_revente=1 ;;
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

readonly REQUETE_GQL='query($entite: String, $mois: String!, $locale: String!, $types: [SalesType!]) {
  consumption {
    getConsumptionInformationList(entityId: $entite, month: $mois, locale: $locale, salesType: $types, limit: 1) {
      total totalBuy totalResell totalMargin
    }
  }
}'

# Le mois en cours est exclu : tant que Sewan n'a pas posé les abonnements, il
# n'affiche que les achats ponctuels, et l'écart n'aurait aucun sens.
mois_clos=$(date -d "$(date '+%Y-%m-01') -1 day" '+%Y-%m')
mois_reference=$(date -d "$(date '+%Y-%m-01') -1 month -1 day" '+%Y-%m')

# $1 : mois AAAA-MM. $2 : types de vente retenus, tableau JSON.
# Dépose le montant dans MONTANT et le nombre de lignes facturées dans LIGNES.
relever_mois() {
    local mois="$1" types="$2" vars champ
    vars=$(jq -nc --arg e "$organisation" --arg m "$mois" --argjson t "$types" \
        '{entite:$e, mois:$m, locale:"fr_fr", types:$t}')
    appel_graphql "$REQUETE_GQL" "$vars" || return 1
    if (( sur_revente == 1 )); then
        champ='.data.consumption.getConsumptionInformationList.totalResell'
    else
        champ='.data.consumption.getConsumptionInformationList.totalBuy'
    fi
    MONTANT=$(echo "$REPONSE_GQL" | jq -r "${champ} // 0" 2>/dev/null)
    LIGNES=$(echo "$REPONSE_GQL" | jq -r '.data.consumption.getConsumptionInformationList.total // 0' 2>/dev/null)
    return 0
}

readonly TYPES_RECURRENT='["USAGE","SUBSCRIPTIONS"]'
readonly TYPES_MATERIEL='["SALE"]'

MONTANT=""; LIGNES=""
if ! relever_mois "$mois_clos" "$TYPES_RECURRENT"; then
    echo "UNKNOWN - ${ERREUR_GQL}"
    exit $STATE_UNKNOWN
fi
montant_clos="$MONTANT"
lignes_clos="$LIGNES"

reference_disponible=1
if ! relever_mois "$mois_reference" "$TYPES_RECURRENT"; then
    reference_disponible=0
    montant_reference=0
else
    montant_reference="$MONTANT"
fi

# Le matériel ne participe pas au verdict, il est publié pour expliquer une
# facture qui monte sans que le récurrent ait bougé.
if relever_mois "$mois_clos" "$TYPES_MATERIEL"; then
    montant_materiel="$MONTANT"
else
    montant_materiel=0
fi

montant_clos=$(printf '%.2f' "$montant_clos" 2>/dev/null) || montant_clos=0
montant_reference=$(printf '%.2f' "$montant_reference" 2>/dev/null) || montant_reference=0
montant_materiel=$(printf '%.2f' "$montant_materiel" 2>/dev/null) || montant_materiel=0

ecart=$(awk -v c="$montant_clos" -v r="$montant_reference" \
    'BEGIN { printf "%.1f", (r > 0 ? (c - r) * 100 / r : 0) }')

perf="'consommation_mois'=${montant_clos};;;0 'consommation_mois_precedent'=${montant_reference};;;0 'ecart'=${ecart}%;;;; 'materiel_mois'=${montant_materiel};;;0 'lignes_facturees'=${lignes_clos};;;0"
detail=""
awk -v m="$montant_materiel" 'BEGIN { exit (m > 0) ? 0 : 1 }' && detail=", matériel ${montant_materiel} € en plus"

if (( reference_disponible == 0 )); then
    echo "OK - Pas de référence sur ${mois_reference}, récurrent de ${mois_clos} : ${montant_clos} €${detail} | ${perf}"
    exit $STATE_OK
fi

trop_faible=$(awk -v c="$montant_clos" -v r="$montant_reference" -v p="$plancher" \
    'BEGIN { print (c < p && r < p) ? 1 : 0 }')
if [[ "$trop_faible" == "1" ]]; then
    echo "OK - Récurrent trop faible pour commenter un écart : ${montant_clos} € sur ${mois_clos} contre ${montant_reference} € sur ${mois_reference}${detail} | ${perf}"
    exit $STATE_OK
fi

echo "OK - Récurrent de ${mois_clos} : ${montant_clos} € contre ${montant_reference} € sur ${mois_reference}, écart ${ecart}%${detail} | ${perf}"
exit $STATE_OK
