#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_postes_comptes_voip.sh
# Description : Comptes VoIP (CENTREX et AML) d'une organisation Sewan : actifs,
#               désactivés, softphones, et surtout les deux anomalies qui
#               laissent un utilisateur sans téléphone sans que personne ne
#               s'en aperçoive : un compte actif auquel aucun appareil n'est
#               rattaché, et un compte porteur d'un message d'erreur de
#               provisioning. Lit l'instantané du collecteur quand il est
#               disponible et frais — sur un parc de plusieurs milliers de postes
#               l'inventaire direct demande des dizaines de requêtes paginées et
#               risque le timeout du moteur — et bascule sur l'API sinon, ce qui
#               la rend autonome sur un petit parc.
# Date        : 2026-12-22
# Version     : 1.3
# Usage       : ./check_sewan_postes_comptes_voip.sh [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-d <rep>] [-A] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Inventaire des comptes VoIP de l'organisation par défaut :
#   ./check_sewan_postes_comptes_voip.sh
#
#   Alerte dès 1 compte en erreur, critique à partir de 5 :
#   ./check_sewan_postes_comptes_voip.sh -w 1 -c 5
#
#   Forcer l'interrogation directe de l'API en ignorant l'instantané :
#   ./check_sewan_postes_comptes_voip.sh -A
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_postes_comptes_voip.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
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
readonly SEUIL_C_DEFAUT=10
readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly FRAICHEUR_DEFAUT=30

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -w  Nombre de comptes en anomalie -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Nombre de comptes en anomalie -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -d  Répertoire du cache (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -F  Âge max de l'instantané en minutes au-delà duquel l'API est interrogée (défaut: ${FRAICHEUR_DEFAUT})"
    echo "  -A  Interroger l'API directement, sans passer par l'instantané"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Une anomalie est un compte actif sans appareil rattaché ou porteur d'un"
    echo "message de provisioning en erreur."
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Tous les comptes actifs sont équipés et sans erreur"
    echo "  1 = WARNING  Comptes en anomalie au-dessus du seuil -w"
    echo "  2 = CRITICAL Comptes en anomalie au-dessus du seuil -c"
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
seuil_warning="$SEUIL_W_DEFAUT"
seuil_critical="$SEUIL_C_DEFAUT"
rep_cache="$REP_CACHE_DEFAUT"
fraicheur_max="$FRAICHEUR_DEFAUT"
forcer_api=0

while getopts "o:C:w:c:d:F:At:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        d) rep_cache="${OPTARG%/}" ;;
        F) fraicheur_max="$OPTARG" ;;
        A) forcer_api=1 ;;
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

readonly REQUETE_GQL='query($org: UUID!, $type: VoiceAccountType!, $p: Pagination) {
  voiceAccount {
    getVoiceAccounts(organizationId: $org, voiceAccountType: $type, pagination: $p) {
      edges {
        id voipLogin identityLastName siteName status isActive isSoftphone
        devices { deviceType deviceModel }
        accountStatusMessages { state message reason }
      }
      pageInfo { count nbPage page }
    }
  }
}'

comptes=""
types_absents=0
source_donnees="API"

# L'instantané du collecteur porte déjà tout ce qu'il faut : le préférer évite
# des dizaines de requêtes paginées à chaque check sur un gros parc.
fichier_cache="${rep_cache}/${organisation}.json"
if (( forcer_api == 0 )) && [[ -r "$fichier_cache" ]]; then
    epoch_collecte=$(jq -r '.collecte.epoch // empty' "$fichier_cache" 2>/dev/null)
    if [[ "$epoch_collecte" =~ ^[0-9]+$ ]]; then
        age_min=$(( ( $(date +%s) - epoch_collecte ) / 60 ))
        if (( age_min <= fraicheur_max )); then
            comptes=$(jq -r '
                .comptes[]
                | [ (.type // "CENTREX"),
                    (.voipLogin // .id),
                    (.siteName // "site inconnu"),
                    (.status // ""),
                    (if .isActive == false then "0" else "1" end),
                    (if .isSoftphone then "1" else "0" end),
                    ((((.detail.appareils // []) + (.devices // [])) | length)),
                    (((.accountStatusMessages // []) | map(select(.state == "ERROR")) | length)),
                    (((.accountStatusMessages // []) | map(select(.state == "ERROR") | (.message // .reason // "erreur")) | join(", "))) ]
                | map(if . == null then "" else tostring end) | join("\u001f")' "$fichier_cache" 2>/dev/null)
            [[ -n "$comptes" ]] && source_donnees="instantané de ${age_min} min"
        fi
    fi
fi

# CENTREX et AML sont deux souscriptions distinctes : l'absence de l'une ne doit
# pas faire échouer la sonde, seule l'absence des deux est anormale.
[[ -n "$comptes" ]] || for type_compte in CENTREX AML; do
    page=1
    nb_pages=1
    while (( page <= nb_pages )); do
        vars=$(jq -nc --arg org "$organisation" --arg t "$type_compte" \
            --argjson page "$page" --argjson limit "$LIMITE_PAGE" \
            '{org:$org, type:$t, p:{page:$page, limit:$limit}}')
        appel_graphql "$REQUETE_GQL" "$vars"
        code_appel=$?
        # Une API muette ou un accès refusé est fatal ; un type non souscrit ne l'est pas
        if (( code_appel == 3 )); then
            echo "UNKNOWN - ${ERREUR_GQL}"
            exit $STATE_UNKNOWN
        fi
        if (( code_appel != 0 )); then
            (( types_absents++ ))
            break
        fi
        lignes=$(echo "$REPONSE_GQL" | jq -r --arg t "$type_compte" '
            .data.voiceAccount.getVoiceAccounts.edges[]?
            | [ $t,
                (.voipLogin // .id),
                (.siteName // "site inconnu"),
                (.status // ""),
                (if .isActive == false then "0" else "1" end),
                (if .isSoftphone then "1" else "0" end),
                ((.devices // []) | length),
                (((.accountStatusMessages // []) | map(select(.state == "ERROR")) | length)),
                (((.accountStatusMessages // []) | map(select(.state == "ERROR") | (.message // .reason // "erreur")) | join(", "))) ]
            | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)
        [[ -n "$lignes" ]] && comptes+="${lignes}"$'\n'
        nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.voiceAccount.getVoiceAccounts.pageInfo.nbPage // 1' 2>/dev/null)
        [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
        (( page++ ))
    done
done

if [[ "$source_donnees" == "API" ]] && (( types_absents >= 2 )); then
    echo "UNKNOWN - Aucun type de compte VoIP interrogeable pour l'organisation ${etiquette_org}"
    exit $STATE_UNKNOWN
fi

nb_total=0; nb_actifs=0; nb_inactifs=0; nb_softphones=0
nb_sans_appareil=0; nb_en_erreur=0
detail=""; nb_aff=0

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r type login site statut actif softphone nb_appareils nb_erreurs messages; do
    [[ -z "$login" ]] && continue
    (( nb_total++ ))

    if [[ "$actif" == "0" ]]; then
        (( nb_inactifs++ ))
        continue
    fi
    (( nb_actifs++ ))
    [[ "$softphone" == "1" ]] && (( nb_softphones++ ))

    if [[ "$nb_erreurs" =~ ^[0-9]+$ ]] && (( nb_erreurs > 0 )); then
        (( nb_en_erreur++ ))
        (( nb_aff < MAX_DETAIL )) && { detail+="${login}@${site} erreur:${messages} / "; (( nb_aff++ )); }
        continue
    fi
    # Un softphone n'a pas de matériel déclaré : l'absence d'appareil n'y est pas une anomalie
    if [[ "$softphone" != "1" ]] && [[ "$nb_appareils" =~ ^[0-9]+$ ]] && (( nb_appareils == 0 )); then
        (( nb_sans_appareil++ ))
        (( nb_aff < MAX_DETAIL )) && { detail+="${login}@${site} sans appareil / "; (( nb_aff++ )); }
    fi
done <<< "$comptes"

if (( nb_total == 0 )); then
    echo "UNKNOWN - Aucun compte VoIP retourné pour l'organisation ${etiquette_org}"
    exit $STATE_UNKNOWN
fi

nb_anomalies=$(( nb_en_erreur + nb_sans_appareil ))
(( nb_anomalies > nb_aff )) && detail+="(+$(( nb_anomalies - nb_aff )) autres) / "

perf="'comptes_total'=${nb_total};;;0 'actifs'=${nb_actifs};;;0 'inactifs'=${nb_inactifs};;;0 'softphones'=${nb_softphones};;;0 'sans_appareil'=${nb_sans_appareil};;;0 'en_erreur'=${nb_en_erreur};;;0"

if (( nb_anomalies >= seuil_critical )); then
    echo "CRITICAL - ${nb_anomalies} compte(s) VoIP en anomalie sur ${nb_actifs} actifs (${nb_en_erreur} en erreur, ${nb_sans_appareil} sans appareil) -> ${detail% / } | ${perf}"
    exit $STATE_CRITICAL
elif (( nb_anomalies >= seuil_warning )); then
    echo "WARNING - ${nb_anomalies} compte(s) VoIP en anomalie sur ${nb_actifs} actifs (${nb_en_erreur} en erreur, ${nb_sans_appareil} sans appareil) -> ${detail% / } | ${perf}"
    exit $STATE_WARNING
else
    echo "OK - ${nb_actifs} compte(s) VoIP actif(s) sur ${nb_total} (${nb_softphones} softphone(s), ${nb_inactifs} désactivé(s)) [${source_donnees}] | ${perf}"
    exit $STATE_OK
fi
