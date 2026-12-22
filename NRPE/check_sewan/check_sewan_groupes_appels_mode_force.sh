#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_groupes_appels_mode_force.sh
# Description : Modes forcés des groupes d'appels Sewan. Un « mode forcé » est une
#               dérogation posée à la main depuis le portail, qui prend le pas sur le
#               calendrier d'ouverture : on ferme le standard ou on renvoie les appels
#               (messagerie, autre groupe, numéro externe) pour un pont, une intempérie,
#               une réunion. Il peut porter une échéance, et se lève alors tout seul.
#               Sans échéance, il ne se lève jamais : c'est le standard resté fermé le
#               lundi matin, que la supervision classique trouve parfaitement sain.
#               L'API rend state=DISABLED quand AUCUN mode forcé n'est posé — le groupe
#               suit son calendrier — et non quand le groupe est fermé.
# Date        : 2026-12-22
# Version     : 1.5
# Usage       : ./check_sewan_groupes_appels_mode_force.sh [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-t <sec>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Forçages de tous les groupes d'appels :
#   ./check_sewan_groupes_appels_mode_force.sh
#
#   Parc où aucun forçage permanent n'est admis :
#   ./check_sewan_groupes_appels_mode_force.sh -w 1 -c 1
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_groupes_appels_mode_force.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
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

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-C <conf>] [-w <n>] [-c <n>] [-t <sec>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -w  Nombre de modes forcés sans échéance ou échus -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Nombre de modes forcés sans échéance ou échus -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Aucun mode forcé, ou uniquement des modes forcés à échéance valide"
    echo "  1 = WARNING  Modes forcés sans échéance ou échus au-dessus du seuil -w"
    echo "  2 = CRITICAL Modes forcés sans échéance ou échus au-dessus du seuil -c"
    echo "  3 = UNKNOWN  API injoignable, accès refusé, ou aucun groupe d'appels"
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

while getopts "o:C:w:c:t:h" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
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

readonly REQ_GROUPES='query($org: UUID, $p: Pagination) {
  callGroups {
    getCallGroups(organizationId: $org, pagination: $p) {
      edges { id name siteName callDispatchMode }
      pageInfo { count nbPage page }
    }
  }
}'

groupes=""
page=1
nb_pages=1

while (( page <= nb_pages )); do
    vars=$(jq -nc --arg org "$organisation" --argjson page "$page" --argjson limit "$LIMITE_PAGE" \
        '{org:$org, p:{page:$page, limit:$limit}}')
    if ! appel_graphql "$REQ_GROUPES" "$vars"; then
        echo "UNKNOWN - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi
    lignes=$(echo "$REPONSE_GQL" | jq -r '
        .data.callGroups.getCallGroups.edges[]?
        | [ .id, (.name // "sans nom"), (.siteName // "site inconnu"), (.callDispatchMode // "") ]
        | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null)
    [[ -n "$lignes" ]] && groupes+="${lignes}"$'\n'
    nb_pages=$(echo "$REPONSE_GQL" | jq -r '.data.callGroups.getCallGroups.pageInfo.nbPage // 1' 2>/dev/null)
    [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
    (( page++ ))
done

declare -A nom_groupe site_groupe mode_groupe
ids_groupes=()
# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r id nom site mode; do
    [[ -z "$id" ]] && continue
    nom_groupe["$id"]="$nom"
    site_groupe["$id"]="$site"
    mode_groupe["$id"]="$mode"
    ids_groupes+=("$id")
done <<< "$groupes"

nb_groupes=${#ids_groupes[@]}
if (( nb_groupes == 0 )); then
    echo "UNKNOWN - Aucun groupe d'appels pour l'organisation ${etiquette_org}"
    exit $STATE_UNKNOWN
fi

resultats=$(mktemp) || { echo "UNKNOWN - Fichier temporaire non créable"; exit $STATE_UNKNOWN; }
trap 'rm -f "$resultats" "${resultats}.ids"' EXIT

indice=0
while (( indice < nb_groupes )); do
    corps_requete=""
    declarations=""
    variables="{}"
    rang=0
    while (( rang < TAILLE_LOT && indice + rang < nb_groupes )); do
        id="${ids_groupes[$((indice + rang))]}"
        declarations+="\$v${rang}: UUID!, "
        corps_requete+="    f${rang}: getForcedConfiguration(callGroupId: \$v${rang}) { state expirationTimestamp destination destinationType }"$'\n'
        variables=$(jq -nc --argjson v "$variables" --arg k "v${rang}" --arg id "$id" '$v + {($k): $id}')
        (( rang++ ))
    done

    requete="query(${declarations%, }) {
  callGroups {
${corps_requete}  }
}"
    if ! appel_graphql "$requete" "$variables"; then
        echo "UNKNOWN - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi

    printf '%s\n' "${ids_groupes[@]:$indice:$rang}" > "${resultats}.ids"
    jq -c --rawfile ids "${resultats}.ids" '
        ($ids | rtrimstr("\n") | split("\n")) as $liste
        | .data.callGroups as $bloc
        | range(0; $liste | length) as $r
        | { id: $liste[$r], valeur: ($bloc["f\($r)"]) }' >> "$resultats" 2>/dev/null <<< "$REPONSE_GQL"

    indice=$(( indice + rang ))
done

# Un forçage sans horodatage d'expiration ne se lèvera pas tout seul : c'est le
# cas du pont de mai qu'on oublie de retirer le lundi. Un forçage daté est
# légitime tant qu'il n'a pas dépassé sa propre échéance.
# Le libelle brut (ENABLED, TRANSFER...) ne dit pas ce que le forcage produit.
decrire_forcage() {
    local type_dest="$1" destination="$2"
    case "$type_dest" in
        HANGUP)     echo "fermé" ;;
        VOICEMAIL)  echo "renvoyé vers la messagerie" ;;
        CALL_GROUP) echo "renvoyé vers un autre groupe${destination:+ (${destination})}" ;;
        CALL_FLOW)  echo "renvoyé vers un scénario d appel${destination:+ (${destination})}" ;;
        HT_ACCOUNT) echo "renvoyé vers un poste${destination:+ (${destination})}" ;;
        TRANSFER)   echo "renvoyé vers un numéro${destination:+ (${destination})}" ;;
        AUDIO)      echo "basculé sur un message audio" ;;
        *)          echo "forcé${destination:+ vers ${destination}}" ;;
    esac
}

maintenant=$(date +%s)
nb_examines=0; nb_forces=0; nb_permanents=0; nb_expires=0
detail=""; nb_aff=0

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r id etat expiration destination type_dest; do
    [[ -z "$id" ]] && continue
    (( nb_examines++ ))
    # DISABLED ne decrit pas un groupe ferme mais le mode force lui-meme, eteint :
    # destination, type et echeance sont alors tous nuls et le groupe suit son calendrier.
    [[ -z "$etat" || "$etat" == "NONE" || "$etat" == "INACTIVE" \
       || "$etat" == "DISABLED" || "$etat" == "OFF" ]] && continue
    (( nb_forces++ ))
    etiquette="${nom_groupe[$id]:-$id}@${site_groupe[$id]:-site inconnu}"

    if [[ -z "$expiration" ]]; then
        (( nb_permanents++ ))
        (( nb_aff < MAX_DETAIL )) && { detail+="${etiquette} $(decrire_forcage "$type_dest" "$destination") sans échéance / "; (( nb_aff++ )); }
        continue
    fi
    epoch_exp=$(date -d "$expiration" +%s 2>/dev/null) || epoch_exp=""
    if [[ -z "$epoch_exp" ]]; then
        (( nb_permanents++ ))
        (( nb_aff < MAX_DETAIL )) && { detail+="${etiquette} $(decrire_forcage "$type_dest" "$destination"), échéance illisible / "; (( nb_aff++ )); }
        continue
    fi
    if (( epoch_exp <= maintenant )); then
        (( nb_expires++ ))
        (( nb_aff < MAX_DETAIL )) && { detail+="${etiquette} $(decrire_forcage "$type_dest" "$destination"), échéance dépassée depuis $(( (maintenant - epoch_exp) / 3600 ))h / "; (( nb_aff++ )); }
    fi
done < <(jq -r '
    [ .id, (.valeur.state // ""), (.valeur.expirationTimestamp // ""),
      (.valeur.destination // ""), (.valeur.destinationType // "") ]
    | map(if . == null then "" else tostring end) | join("\u001f")' "$resultats" 2>/dev/null)

anomalies=$(( nb_permanents + nb_expires ))
(( anomalies > nb_aff )) && detail+="(+$(( anomalies - nb_aff )) autres) / "

perf="'groupes'=${nb_examines};;;0 'modes_forces_actifs'=${nb_forces};;;0 'sans_echeance'=${nb_permanents};;;0 'echeance_depassee'=${nb_expires};;;0 'anomalies'=${anomalies};${seuil_warning};${seuil_critical};0"
libelle="mode(s) forcé(s) que rien ne lèvera"

if (( anomalies >= seuil_critical )); then
    echo "CRITICAL - ${anomalies} ${libelle} sur ${nb_examines} groupe(s) d'appels -> ${detail% / } | ${perf}"
    exit $STATE_CRITICAL
elif (( anomalies >= seuil_warning )); then
    echo "WARNING - ${anomalies} ${libelle} sur ${nb_examines} groupe(s) d'appels -> ${detail% / } | ${perf}"
    exit $STATE_WARNING
fi
if (( nb_forces == 0 )); then
    echo "OK - ${nb_examines} groupe(s) d'appels, aucun mode forcé en cours : tous suivent leur calendrier | ${perf}"
else
    echo "OK - ${nb_examines} groupe(s) d'appels, ${nb_forces} mode(s) forcé(s) en cours, tous à échéance valide | ${perf}"
fi
exit $STATE_OK
