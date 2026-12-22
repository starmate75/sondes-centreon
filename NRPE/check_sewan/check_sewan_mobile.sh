#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_mobile.sh
# Description : Lignes mobiles d'une organisation Sewan et leur état. Distingue
#               les lignes en service des lignes rejetées, restreintes ou
#               suspendues, et remonte les erreurs d'activation qui laissent
#               une carte SIM livrée mais inutilisable. Les lignes résiliées
#               sont comptées à part : leur fin de vie est voulue.
#               Lit par défaut l'instantané horaire de collecte_sewan_organisation.sh :
#               interrogée en direct à chaque contrôle, elle approchait ou dépassait les
#               60 s au bout desquels le moteur Centreon coupe un check. -L interroge
#               l'API en direct.
# Date        : 2026-12-22
# Version     : 1.5
# Usage       : ./check_sewan_mobile.sh [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   État du parc mobile de l'organisation par défaut :
#   ./check_sewan_mobile.sh
#
#   Alerte dès 1 ligne en anomalie, critique à partir de 5 :
#   ./check_sewan_mobile.sh -w 1 -c 5
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_mobile.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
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
# Quelques lignes suspendues sur un parc de plusieurs milliers relèvent de la gestion
# contractuelle, pas de la panne : le verdict porte sur la part du parc touchée.
readonly SEUIL_W_DEFAUT=50
readonly SEUIL_C_DEFAUT=70
readonly MAX_PAGES_DEFAUT=50

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -s  Superviser un site plutôt que l'organisation (UUID du site)"
    echo "  -w  Part en % des lignes du parc en anomalie -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Part en % des lignes du parc en anomalie -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -p  Nombre maximum de pages rapatriées (défaut: ${MAX_PAGES_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -d  Répertoire de l'instantané de collecte_sewan_organisation.sh (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -F  Âge maximal de l'instantané en minutes (défaut: ${FRAICHEUR_DEFAUT})"
    echo "  -L  Interroger l'API en direct au lieu de l'instantané (recette manuelle)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Anomalie : ligne rejected / restricted / suspended, ou porteuse d'une"
    echo "erreur d'activation."
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Toutes les lignes actives sont en service"
    echo "  1 = WARNING  Lignes en anomalie au-dessus du seuil -w"
    echo "  2 = CRITICAL Lignes en anomalie au-dessus du seuil -c"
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
seuil_warning="$SEUIL_W_DEFAUT"
seuil_critical="$SEUIL_C_DEFAUT"
max_pages="$MAX_PAGES_DEFAUT"

rep_cache="$REP_CACHE_DEFAUT"
fraicheur_max="$FRAICHEUR_DEFAUT"
direct=0
while getopts "d:F:Lo:C:s:w:c:p:t:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        s) site="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        p) max_pages="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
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

# Sans recursive, une organisation revendeuse ne remonte aucune ligne : elles sont
# portées par ses sous-organisations (1 784 lignes chez le client contre 0).
readonly REQUETE_GQL='query($owner: OwnerInput!, $p: Pagination, $recursif: Boolean) {
  mobileTelephony {
    getMobileLines(owner: $owner, pagination: $p, recursive: $recursif) {
      edges { id number status phoneNumberStatus activationError }
      pageInfo { count nbPage page }
    }
  }
}'

# L'instantané ne couvre que l'organisation : un site désigné par -s s'interroge en direct.
[[ -n "$site" ]] && direct=1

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
if [[ -n "$site" ]]; then
    proprietaire=$(jq -nc --arg id "$site" '{id:$id, type:"site"}')
else
    proprietaire=$(jq -nc --arg id "$organisation" '{id:$id, type:"organization"}')
fi

lignes_brutes=""
page=1
nb_pages=1
tronque=0

while (( page <= nb_pages )); do
    if (( page > max_pages )); then
        # Au-delà du plafond, les comptages restent indicatifs mais partiels :
        # le signaler vaut mieux que d'annoncer un total faux.
        tronque=1
        break
    fi
    vars=$(jq -nc --argjson owner "$proprietaire" --argjson page "$page" --argjson limit "$LIMITE_PAGE" \
        '{owner:$owner, p:{page:$page, limit:$limit}, recursif: true}')
    if ! appel_graphql "$REQUETE_GQL" "$vars"; then
        echo "UNKNOWN - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi
    lot=$(echo "$REPONSE_GQL" | jq -r '
        .data.mobileTelephony.getMobileLines.edges[]?
        | [ (.number // .id // "sans numéro"), (.status // "inconnu"), (.activationError // "") ]
        | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)
    [[ -n "$lot" ]] && lignes_brutes+="${lot}"$'\n'
    nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.mobileTelephony.getMobileLines.pageInfo.nbPage // 1' 2>/dev/null)
    [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
    (( page++ ))
done
else
    erreur_instantane=$(jq -r '.mobile.erreur // ""' "$fichier_cache")
    if [[ -n "$erreur_instantane" ]]; then
        echo "UNKNOWN - ${erreur_instantane}"
        exit $STATE_UNKNOWN
    fi
    tronque=$(jq -r 'if .mobile.tronque then 1 else 0 end' "$fichier_cache")
    lignes_brutes=$(jq -r '
        .mobile.lignes[]
        | [ (.number // .id // "sans numéro"), (.status // "inconnu"), (.activationError // "") ]
        | map(if . == null then "" else tostring end) | join("\u001f")' "$fichier_cache" 2>/dev/null)
fi

nb_total=0; nb_en_service=0; nb_anomalies=0; nb_transition=0; nb_resiliees=0
detail=""; nb_aff=0

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r numero statut erreur; do
    [[ -z "$numero" ]] && continue
    (( nb_total++ ))
    case "$statut" in
        used)
            if [[ -n "$erreur" ]]; then
                (( nb_anomalies++ ))
                (( nb_aff < MAX_DETAIL )) && { detail+="${numero}(activation: ${erreur}) / "; (( nb_aff++ )); }
            else
                (( nb_en_service++ ))
            fi
            ;;
        rejected|restricted|suspended)
            (( nb_anomalies++ ))
            (( nb_aff < MAX_DETAIL )) && { detail+="${numero}(${statut}) / "; (( nb_aff++ )); }
            ;;
        cancelled|terminated|scheduledTermination)
            (( nb_resiliees++ ))
            ;;
        *)
            # Tout ce qui finit par InProgress est un état transitoire de commande
            (( nb_transition++ ))
            ;;
    esac
done <<< "$lignes_brutes"

(( nb_anomalies > nb_aff )) && detail+="(+$(( nb_anomalies - nb_aff )) autres) / "

if (( nb_total == 0 )); then
    echo "UNKNOWN - Aucune ligne mobile retournée pour ce périmètre"
    exit $STATE_UNKNOWN
fi

mention_tronque=""
(( tronque == 1 )) && mention_tronque=" [inventaire partiel : plafond de ${max_pages} pages atteint]"

taux_anomalies=$(awk -v a="$nb_anomalies" -v t="$nb_total" 'BEGIN { printf "%.1f", (t > 0 ? a * 100 / t : 0) }')
taux_entier=${taux_anomalies%.*}
perf="'lignes_total'=${nb_total};;;0 'en_service'=${nb_en_service};;;0 'anomalies'=${nb_anomalies};;;0 'taux_anomalies'=${taux_anomalies}%;${seuil_warning};${seuil_critical};0;100 'en_transition'=${nb_transition};;;0 'resiliees'=${nb_resiliees};;;0"

if (( taux_entier >= seuil_critical )); then
    echo "CRITICAL - ${nb_anomalies} ligne(s) mobile(s) en anomalie sur ${nb_total} (${taux_anomalies}%) -> ${detail}${mention_tronque}| ${perf}"
    exit $STATE_CRITICAL
elif (( taux_entier >= seuil_warning )); then
    echo "WARNING - ${nb_anomalies} ligne(s) mobile(s) en anomalie sur ${nb_total} (${taux_anomalies}%) -> ${detail}${mention_tronque}| ${perf}"
    exit $STATE_WARNING
else
    echo "OK - ${nb_en_service} ligne(s) mobile(s) en service sur ${nb_total}, ${nb_anomalies} en anomalie (${taux_anomalies}%), ${nb_transition} en cours, ${nb_resiliees} résiliée(s)${mention_tronque} | ${perf}"
    exit $STATE_OK
fi
