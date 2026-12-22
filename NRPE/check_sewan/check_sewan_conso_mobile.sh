#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_conso_mobile.sh
# Description : Consommation mobile facturée de l'entité Sewan sur le mois en cours,
#               ventilée par nature (voix, SMS, MMS, data) et comparée au mois
#               précédent ramené au prorata des jours écoulés. Distincte de
#               check_sewan_conso, qui porte sur la consommation
#               téléphonique globale : le hors-forfait data d'une flotte mobile
#               n'y apparaît pas, et c'est pourtant lui qui fait les factures
#               surprises après un déplacement à l'étranger.
# Date        : 2026-12-22
# Version     : 1.5
# Usage       : ./check_sewan_conso_mobile.sh [-o <entityId>] [-C <conf>] [-w <pct>] [-c <pct>] [-M <montant>] [-P <montant>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Consommation mobile de l'entité par défaut :
#   ./check_sewan_conso_mobile.sh
#
#   Alerte dès 25% au-dessus du prorata, critique à 60% :
#   ./check_sewan_conso_mobile.sh -w 25 -c 60
#
#   Plafond absolu : critique au-delà de 2000 € quel que soit l'écart :
#   ./check_sewan_conso_mobile.sh -P 2000
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_conso_mobile.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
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
readonly SEUIL_W_DEFAUT=30
readonly SEUIL_C_DEFAUT=75
readonly TAILLE_LOT=20
readonly PLANCHER_DEFAUT=20

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <entityId>] [-C <conf>] [-w <pct>] [-c <pct>] [-M <montant>] [-P <montant>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -w  Écart en % au-dessus du prorata -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Écart en % au-dessus du prorata -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -M  Montant plancher sous lequel aucun écart n'est jugé (défaut: ${PLANCHER_DEFAUT} €)"
    echo "  -P  Plafond absolu en € déclenchant un CRITICAL (désactivé par défaut)"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Consommation dans le prorata attendu"
    echo "  1 = WARNING  Écart au-dessus du seuil -w"
    echo "  2 = CRITICAL Écart au-dessus du seuil -c, ou plafond -P atteint"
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
plancher="$PLANCHER_DEFAUT"
plafond=""

while getopts "o:C:w:c:M:P:t:Ah" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        M) plancher="$OPTARG" ;;
        P) plafond="$OPTARG" ;;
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

# type n'est pas sélectionné : Sewan le renvoie vide alors qu'il est déclaré obligatoire, et
# l'erreur annule toute la réponse. La ventilation se fait par unité (min, SMS, Mbytes).
readonly REQ_CONSO='query($e: ID!, $m: Int!, $y: Int!) {
  mobileTelephony {
    getEntityConsumptionSummary(entityId: $e, month: $m, year: $y) {
      consumptions { productName totalQuantity dimension totalAmount totalCount totalFeeWithNoTax }
    }
  }
}'

mois_courant=$(date +%-m)
annee_courante=$(date +%Y)
jour_courant=$(date +%-d)
jours_mois=$(date -d "$(date +%Y-%m-01) +1 month -1 day" +%-d)

mois_precedent=$(date -d "$(date +%Y-%m-01) -1 month" +%-m)
annee_precedente=$(date -d "$(date +%Y-%m-01) -1 month" +%Y)

lire_mois() {
    local mois="$1" annee="$2" vars
    vars=$(jq -nc --arg e "$organisation" --argjson m "$mois" --argjson y "$annee" '{e:$e, m:$m, y:$y}')
    if ! appel_graphql "$REQ_CONSO" "$vars"; then
        return 3
    fi
    LIGNES_CONSO=$(echo "$REPONSE_GQL" | jq -r '
        (.data.mobileTelephony.getEntityConsumptionSummary.consumptions // [])[]
        | [ (.dimension // "?"), (.totalAmount // .totalFeeWithNoTax // 0), (.totalQuantity // 0), (.dimension // ""), (.totalCount // 0) ]
        | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)
    return 0
}

LIGNES_CONSO=""
if ! lire_mois "$mois_courant" "$annee_courante"; then
    echo "UNKNOWN - ${ERREUR_GQL}"
    exit $STATE_UNKNOWN
fi
lignes_courant="$LIGNES_CONSO"

montant_courant=0
detail_types=""
perf_types=""
# Plusieurs produits partagent une unité (trois forfaits data en Mbytes) : ils sont
# cumulés par unité avant affichage.
declare -A montant_unite quantite_unite
# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r type montant quantite _; do
    [[ -z "$type" ]] && continue
    montant_courant=$(awk -v a="$montant_courant" -v b="$montant" 'BEGIN { printf "%.2f", a + b }')
    montant_unite[$type]=$(awk -v a="${montant_unite[$type]:-0}" -v b="$montant" 'BEGIN { printf "%.2f", a + b }')
    quantite_unite[$type]=$(awk -v a="${quantite_unite[$type]:-0}" -v b="$quantite" 'BEGIN { printf "%.0f", a + b }')
done <<< "$lignes_courant"
for type in "${!quantite_unite[@]}"; do
    detail_types+="${type} ${montant_unite[$type]}€/${quantite_unite[$type]} / "
    perf_types+="'conso_${type}'=${montant_unite[$type]};;;0 'quantite_${type}'=${quantite_unite[$type]};;;0 "
done

if [[ -z "$lignes_courant" ]]; then
    echo "OK - Aucune consommation mobile déclarée pour l'organisation sur le mois en cours | 'conso_mois'=0.00;;;0 'ecart_prorata'=0.0%;${seuil_warning};${seuil_critical};0"
    exit $STATE_OK
fi

# Sewan peut ne communiquer que des quantités (montants vides) : comparer des montants
# nuls rendrait un OK vide de sens, la sonde publie alors les quantités sans verdict.
if [[ "$montant_courant" == "0.00" ]]; then
    echo "OK - Montants non communiqués par Sewan sur le mois en cours, quantités consommées : ${detail_types% / } | 'conso_mois'=0.00;;;0 ${perf_types}"
    exit $STATE_OK
fi

if ! lire_mois "$mois_precedent" "$annee_precedente"; then
    echo "UNKNOWN - ${ERREUR_GQL}"
    exit $STATE_UNKNOWN
fi
montant_precedent=0
while IFS=$'\x1f' read -r type montant reste; do
    [[ -z "$type" ]] && continue
    montant_precedent=$(awk -v a="$montant_precedent" -v b="$montant" 'BEGIN { printf "%.2f", a + b }')
done <<< "$LIGNES_CONSO"

# Comparer au mois précédent complet donnerait toujours une baisse en début de
# mois : la référence est le mois précédent ramené aux jours déjà écoulés.
reference=$(awk -v p="$montant_precedent" -v j="$jour_courant" -v n="$jours_mois" \
    'BEGIN { printf "%.2f", (n > 0 ? p * j / n : 0) }')
ecart=$(awk -v c="$montant_courant" -v r="$reference" \
    'BEGIN { printf "%.1f", (r > 0 ? (c - r) * 100 / r : 0) }')

perf="'conso_mois'=${montant_courant};;;0 'conso_reference'=${reference};;;0 'ecart_prorata'=${ecart}%;${seuil_warning};${seuil_critical}; ${perf_types}"

# Sous le plancher, un écart en pourcentage n'a aucun sens : quelques euros de
# base font des variations de plusieurs centaines de pour cent.
sous_plancher=$(awk -v c="$montant_courant" -v p="$plancher" 'BEGIN { print (c < p) ? 1 : 0 }')
if (( sous_plancher == 1 )); then
    echo "OK - Consommation mobile trop faible pour juger d un ecart : ${montant_courant} € au ${jour_courant} du mois (référence prorata ${reference} €) -> ${detail_types% / } | ${perf}"
    exit $STATE_OK
fi

verdict=$(awk -v v="$ecart" -v w="$seuil_warning" -v c="$seuil_critical" \
    'BEGIN { if (v >= c) print "c"; else if (v >= w) print "w"; else print "o" }')
depasse_plafond=0
[[ -n "$plafond" ]] && depasse_plafond=$(awk -v c="$montant_courant" -v p="$plafond" 'BEGIN { print (c >= p) ? 1 : 0 }')
(( depasse_plafond == 1 )) && verdict="c"

case "$verdict" in
    c) echo "CRITICAL - Consommation mobile ${montant_courant} € au ${jour_courant} du mois, ${ecart}% au-dessus du prorata (${reference} €) -> ${detail_types% / } | ${perf}"; exit $STATE_CRITICAL ;;
    w) echo "WARNING - Consommation mobile ${montant_courant} € au ${jour_courant} du mois, ${ecart}% au-dessus du prorata (${reference} €) -> ${detail_types% / } | ${perf}"; exit $STATE_WARNING ;;
esac
echo "OK - Consommation mobile ${montant_courant} € au ${jour_courant} du mois (prorata attendu ${reference} €, écart ${ecart}%) -> ${detail_types% / } | ${perf}"
exit $STATE_OK
