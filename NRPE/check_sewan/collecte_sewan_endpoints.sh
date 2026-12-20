#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : collecte_sewan_endpoints.sh
# Description : Collecteur du parc téléphonique Sewan. Les informations d'un
#               poste (enregistrement SIP, appareil rattaché, messagerie,
#               licence Webex) ne s'obtiennent que compte par compte : un parc
#               de plusieurs milliers de postes interrogé à chaque check
#               saturerait l'API. Ce collecteur passe une fois, regroupe les
#               comptes par lots d'alias GraphQL dans une même requête HTTP,
#               interroge plusieurs lots en parallèle, et dépose un instantané
#               JSON que les sondes check_sewan_postes, check_sewan_postes_dect,
#               check_sewan_postes_endpoints_sip, check_sewan_postes_comptes_voip,
#               check_sewan_postes_messagerie_vocale, check_sewan_collaboration_webex,
#               check_sewan_postes_ne_pas_deranger et check_sewan_enregistrement_appels
#               lisent sans toucher à l'API.
# Date        : 2026-08-31
# Version     : 2.7
# Usage       : ./collecte_sewan_endpoints.sh -o <organizationId> [-C <conf>] [-d <rep>] [-l <lot>] [-P <n>] [-A] [-v]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Collecte du parc d'une organisation :
#   ./collecte_sewan_endpoints.sh -o 3f2a1b4c-0000-0000-0000-000000000000
#
#   Parc de plusieurs milliers de postes, collecte étendue, 8 lots en parallèle :
#   ./collecte_sewan_endpoints.sh -A -P 8
#
#   --- Planification : crontab de centreon-engine, éditée depuis root ---
#   crontab -u centreon-engine -e
#   */10 * * * * /usr/lib/centreon/plugins/collecte_sewan_endpoints.sh -A -P 8 -C /etc/centreon/sewan_credentials.conf -d /var/lib/centreon/sewan 2>&1 | logger -t collecte_sewan_endpoints
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly TIMEOUT_DEFAUT=60
readonly LIMITE_PAGE=100
readonly LOT_DEFAUT=40
readonly PARALLELISME_DEFAUT=4
readonly STATE_OK=0
readonly STATE_UNKNOWN=3

afficher_aide() {
    echo "Usage : $(basename "$0") -o <organizationId> [-C <conf>] [-d <rep>] [-l <lot>] [-P <n>] [-A] [-v]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -d  Répertoire du cache (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -l  Nombre de comptes par requête GraphQL (défaut: ${LOT_DEFAUT})"
    echo "  -P  Nombre de requêtes menées en parallèle (défaut: ${PARALLELISME_DEFAUT})"
    echo "  -A  Collecte étendue : messagerie vocale, Webex, ne pas déranger, enregistrement"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -v  Mode verbeux"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Sortie : <rep>/<organizationId>.json"
    exit 0
}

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
rep_cache="$REP_CACHE_DEFAUT"
timeout_api="$TIMEOUT_DEFAUT"
taille_lot="$LOT_DEFAUT"
parallelisme="$PARALLELISME_DEFAUT"
collecte_etendue=0
verbeux=0

while getopts "o:C:d:l:P:t:Avh" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        d) rep_cache="${OPTARG%/}" ;;
        l) taille_lot="$OPTARG" ;;
        P) parallelisme="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        A) collecte_etendue=1 ;;
        v) verbeux=1 ;;
        h) afficher_aide ;;
        *) echo "Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

journal() { (( verbeux == 1 )) && echo "[$(date '+%H:%M:%S')] $*"; return 0; }

for reglage in taille_lot parallelisme; do
    [[ "${!reglage}" =~ ^[0-9]+$ ]] && (( ${!reglage} >= 1 )) && continue
    echo "ERREUR - Réglage invalide : ${reglage}=${!reglage}"
    exit $STATE_UNKNOWN
done

if ! command -v jq &>/dev/null; then
    echo "ERREUR - la commande jq est requise mais absente"
    exit $STATE_UNKNOWN
fi
if [[ ! -r "$fichier_conf" ]]; then
    echo "ERREUR - Fichier de credentials illisible : ${fichier_conf}"
    exit $STATE_UNKNOWN
fi
# shellcheck source=/dev/null
source "$fichier_conf" 2>/dev/null || {
    echo "ERREUR - Fichier de credentials non exploitable : ${fichier_conf}"
    exit $STATE_UNKNOWN
}
if [[ -z "${SEWAN_TOKEN:-}" && -z "${SEWAN_COOKIE:-}" ]]; then
    echo "ERREUR - Aucun accès renseigné dans ${fichier_conf} (SEWAN_TOKEN ou SEWAN_COOKIE)"
    exit $STATE_UNKNOWN
fi
[[ -z "$organisation" ]] && organisation="${SEWAN_ORGANISATION_ID:-}"
if [[ -z "$organisation" ]]; then
    echo "ERREUR - Organisation Sewan non précisée (-o ou SEWAN_ORGANISATION_ID)"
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

mkdir -p "$rep_cache" 2>/dev/null || {
    echo "ERREUR - Répertoire de cache non créable : ${rep_cache}"
    exit $STATE_UNKNOWN
}

# Tout l'état intermédiaire transite par des fichiers : sur un parc de plusieurs
# milliers de postes, repasser un JSON accumulé en argument de jq dépasse la
# taille maximale d'un argument (128 Ko) et fait échouer la collecte.
travail=$(mktemp -d "${TMPDIR:-/tmp}/sewan_collecte.XXXXXX") || {
    echo "ERREUR - Répertoire de travail non créable"
    exit $STATE_UNKNOWN
}
trap 'rm -rf "$travail"' EXIT

# Le corps de requête part par l'entrée standard de curl (--data @-) pour la même
# raison : une requête de 40 alias dépasse largement la limite d'un argument.
CORPS_REQUETE=""
construire_corps() {
    local requete="$1" variables="${2:-null}" fichier="$3"
    jq -nc --arg q "$requete" --argjson v "$variables" '{query:$q, variables:$v}' > "$fichier"
}

interroger() {
    local fichier_corps="$1" fichier_sortie="$2"
    curl -s --max-time "$timeout_api" --connect-timeout 5 \
        "${entetes_auth[@]}" \
        -H "Content-Type: application/json" \
        -X POST --data-binary "@${fichier_corps}" \
        "$SEWAN_URL_API" > "$fichier_sortie" 2>/dev/null
}

# Renvoie 0 si la réponse est exploitable, 1 sur erreur métier ou réponse illisible,
# 3 si l'API est injoignable, 4 si l'accès est refusé.
# Le message part dans ERREUR_GQL.
ERREUR_GQL=""
verifier_reponse() {
    local fichier="$1" code_curl="$2" code_gql message
    ERREUR_GQL=""
    if (( code_curl != 0 )) || [[ ! -s "$fichier" ]]; then
        ERREUR_GQL="API Sewan injoignable (curl exit: ${code_curl} - $(traduire_erreur_curl "$code_curl"))"
        return 3
    fi
    # Une page d'erreur non JSON passait ce contrôle : le dépouillement échouait ensuite
    # sans bruit et tout le lot devenait « non collecté ».
    if ! jq -e . "$fichier" &>/dev/null; then
        ERREUR_GQL="Réponse non JSON de l'API Sewan"
        return 1
    fi
    code_gql=$(jq -r '.errors[0].extensions.code // empty' "$fichier" 2>/dev/null)
    message=$(jq -r '.errors[0].message // empty' "$fichier" 2>/dev/null)
    if [[ "$code_gql" == "UNAUTHENTICATED" || "$code_gql" == "FORBIDDEN" ]]; then
        ERREUR_GQL="Accès Sewan refusé (${code_gql}) : ${message}"
        return 4
    fi
    if [[ -n "$message" ]]; then
        ERREUR_GQL="Erreur GraphQL Sewan : ${message}"
        return 1
    fi
    return 0
}

# Une réponse de lot est exploitable si curl a abouti, qu'elle est du JSON et ne porte
# aucune erreur GraphQL.
lot_exploitable() {
    local fichier="$1" code_curl="$2"
    (( code_curl == 0 )) || return 1
    [[ -s "$fichier" ]] || return 1
    jq -e 'type == "object" and ((.errors // []) | length) == 0' "$fichier" &>/dev/null
}

# Interroge un lot, avec une seconde tentative si la première réponse n'est pas
# exploitable. Sans reprise, une erreur passagère de Sewan faisait perdre d'un coup les
# comptes du lot : 38 sur 43 dans la nuit du 2026-09-12, deux fois en neuf heures.
interroger_lot() {
    local numero="$1" essai code statut=1
    for essai in 1 2; do
        interroger "${travail}/corps_${numero}.json" "${travail}/reponse_${numero}.json"
        code=$?
        echo "$code" > "${travail}/code_${numero}.txt"
        if lot_exploitable "${travail}/reponse_${numero}.json" "$code"; then
            statut=0
            break
        fi
        if (( essai == 1 )); then
            : > "${travail}/reprise_${numero}"
            sleep 2
        fi
    done
    return $statut
}

# Interroge les champs étendus d'un lot. Appelée hors parallélisme : le service de
# messagerie Sewan expire dès que plusieurs lots l'interrogent en même temps (80 comptes
# sur 87 en échec avec -P 8), alors qu'il répond sans faute lot après lot.
interroger_etendu() {
    local numero="$1" essai
    for essai in 1 2; do
        interroger "${travail}/corps_${numero}_etendu.json" "${travail}/reponse_${numero}_etendu.json"
        lot_exploitable "${travail}/reponse_${numero}_etendu.json" $? && return 0
        (( essai == 1 )) && sleep 2
    done
    return 1
}

readonly REQ_COMPTES='query($org: UUID!, $type: VoiceAccountType!, $p: Pagination) {
  voiceAccount {
    getVoiceAccounts(organizationId: $org, voiceAccountType: $type, pagination: $p) {
      edges {
        id type voipLogin identityFirstName identityLastName siteName siteId
        status isActive isSoftphone isWebexAllowed
        accountPhoneNumbers { phoneNumber }
        devices { id deviceType deviceModel deviceBrand deviceIdentifier }
        accountStatusMessages { objectType state message reason }
      }
      pageInfo { count nbPage page }
    }
  }
}'

debut_epoch=$(date +%s)
fichier_comptes="${travail}/comptes.ndjson"
fichier_details="${travail}/details.ndjson"
: > "$fichier_comptes"
: > "$fichier_details"
nb_erreurs=0
types_absents=0

# ── Inventaire des comptes VoIP (CENTREX puis AML) ─────────────────────────
for type_compte in CENTREX AML; do
    page=1
    nb_pages=1
    while (( page <= nb_pages )); do
        vars=$(jq -nc --arg org "$organisation" --arg t "$type_compte" \
            --argjson page "$page" --argjson limit "$LIMITE_PAGE" \
            '{org:$org, type:$t, p:{page:$page, limit:$limit}}')
        construire_corps "$REQ_COMPTES" "$vars" "${travail}/corps_comptes.json"
        # Une seconde tentative sur timeout : l'inventaire conditionne toute la collecte,
        # et l'API Sewan a des passages lents isolés (60 s dépassées le 2026-09-25 sur une
        # requête qui répond en 0,7 s le reste du temps).
        for essai in 1 2; do
            interroger "${travail}/corps_comptes.json" "${travail}/reponse_comptes.json"
            code_curl=$?
            verifier_reponse "${travail}/reponse_comptes.json" "$code_curl"
            code_verif=$?
            (( code_verif == 3 && essai == 1 )) || break
            journal "type ${type_compte} : ${ERREUR_GQL}, nouvelle tentative"
            sleep 5
        done
        if (( code_verif >= 3 )); then
            echo "ERREUR - ${ERREUR_GQL}"
            exit $STATE_UNKNOWN
        fi
        if (( code_verif != 0 )); then
            # Un type de compte non souscrit ne doit pas faire échouer la collecte
            journal "type ${type_compte} : inventaire indisponible (${ERREUR_GQL})"
            (( types_absents++ ))
            break
        fi
        jq -c '.data.voiceAccount.getVoiceAccounts.edges[]?' \
            "${travail}/reponse_comptes.json" >> "$fichier_comptes" 2>/dev/null
        nb_pages=$(jq -r '.data.voiceAccount.getVoiceAccounts.pageInfo.nbPage // 1' \
            "${travail}/reponse_comptes.json" 2>/dev/null)
        [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
        journal "type ${type_compte} : page ${page}/${nb_pages}"
        (( page++ ))
    done
done

if (( types_absents >= 2 )); then
    echo "ERREUR - Aucun type de compte VoIP interrogeable pour l'organisation ${etiquette_org}"
    exit $STATE_UNKNOWN
fi

nb_comptes=$(wc -l < "$fichier_comptes")
journal "${nb_comptes} compte(s) VoIP inventorié(s)"

if (( nb_comptes == 0 )); then
    echo "ERREUR - Aucun compte VoIP retourné pour l'organisation ${etiquette_org}"
    exit $STATE_UNKNOWN
fi

# ── Détail par compte, par lots d'alias, plusieurs lots en parallèle ────────
mapfile -t ids < <(jq -r '.id' "$fichier_comptes")
total=${#ids[@]}
indice=0
numero_lot=0
actifs=0

while (( indice < total )); do
    corps_requete=""
    corps_etendu=""
    declarations=""
    variables="{}"
    rang=0

    while (( rang < taille_lot && indice + rang < total )); do
        id="${ids[$((indice + rang))]}"
        declarations+="\$v${rang}: UUID!, "
        corps_requete+="    s${rang}: getVoipStatus(voiceAccountId: \$v${rang}) { edges { endpointType uri expiration linePort publicIP publicPort privateIP privatePort userAgent } }"$'\n'
        corps_requete+="    d${rang}: getVoiceAccountAssignedDevices(voiceAccountId: \$v${rang}) { edges { deviceId deviceType model identifier assignedAt } }"$'\n'
        if (( collecte_etendue == 1 )); then
            corps_etendu+="    m${rang}: getVoicemailSettings(voiceAccountId: \$v${rang}) { isVoicemailEnabled isEmailNotificationsEnabled emailVoicemailAddress isRetrievalNumberEnabled }"$'\n'
            corps_etendu+="    w${rang}: getVoiceAccountWebex(voiceAccountId: \$v${rang}) { isActive license }"$'\n'
            corps_etendu+="    n${rang}: getDoNotDisturb(voiceAccountId: \$v${rang}) { isEnabled }"$'\n'
            corps_etendu+="    e${rang}: getRecordingStatuses(voiceAccountIds: [\$v${rang}]) { voiceAccountId recordingMode recordingStatus recordingCallType }"$'\n'
        fi
        variables=$(jq -nc --argjson v "$variables" --arg k "v${rang}" --arg id "$id" '$v + {($k): $id}')
        (( rang++ ))
    done

    requete="query(${declarations%, }) {
  voiceAccount {
${corps_requete}  }
}"

    construire_corps "$requete" "$variables" "${travail}/corps_${numero_lot}.json"
    # Les champs étendus partent dans une requête à part : getVoicemailSettings est
    # non nullable, et quand le service de messagerie Sewan expire sur un seul compte,
    # GraphQL propage le null jusqu'à voiceAccount et efface les enregistrements SIP
    # des 40 comptes du lot. Le 2026-09-25, 80 comptes sur 87 perdus de cette façon
    # mettaient toutes les sondes de postes en UNKNOWN.
    if [[ -n "$corps_etendu" ]]; then
        construire_corps "query(${declarations%, }) {
  voiceAccount {
${corps_etendu}  }
}" "$variables" "${travail}/corps_${numero_lot}_etendu.json"
    fi
    # La liste des identifiants du lot accompagne la requête : elle sert à
    # réassocier chaque alias à son compte au dépouillement.
    printf '%s\n' "${ids[@]:$indice:$rang}" > "${travail}/ids_${numero_lot}.txt"

    interroger_lot "$numero_lot" &

    (( actifs++ ))
    if (( actifs >= parallelisme )); then
        wait -n
        (( actifs-- ))
    fi

    indice=$(( indice + rang ))
    (( numero_lot++ ))
done
wait

if (( collecte_etendue == 1 )); then
    for (( n = 0; n < numero_lot; n++ )); do
        interroger_etendu "$n" || journal "lot ${n} : champs étendus non collectés"
    done
fi

nb_reprises=$(find "$travail" -maxdepth 1 -name 'reprise_*' | wc -l)
journal "${numero_lot} lot(s) interrogé(s), ${nb_reprises} repris, dépouillement"

# ── Dépouillement des lots ─────────────────────────────────────────────────
for (( n = 0; n < numero_lot; n++ )); do
    code_curl=$(cat "${travail}/code_${n}.txt" 2>/dev/null)
    [[ "$code_curl" =~ ^[0-9]+$ ]] || code_curl=1
    verifier_reponse "${travail}/reponse_${n}.json" "$code_curl"
    code_verif=$?
    # Un lot injoignable après reprise est écarté, ses comptes marqués non collectés :
    # arrêter toute la collecte pour un lot laisserait l'instantané précédent vieillir.
    if (( code_verif == 4 )); then
        echo "ERREUR - ${ERREUR_GQL}"
        exit $STATE_UNKNOWN
    fi
    if (( code_verif != 0 )); then
        journal "lot ${n} : ${ERREUR_GQL}"
        (( nb_erreurs++ ))
        continue
    fi
    # jq réassocie lui-même alias et identifiants : aucune boucle bash par compte.
    # Réponse étendue absente ou en erreur : champs à null, marqués par etendu_en_erreur.
    fichier_etendu="${travail}/reponse_${n}_etendu.json"
    jq -e . "$fichier_etendu" &>/dev/null || echo '{}' > "$fichier_etendu"
    jq -c --rawfile ids "${travail}/ids_${n}.txt" --slurpfile ext "$fichier_etendu" \
        --argjson etendue "$collecte_etendue" '
        ($ids | rtrimstr("\n") | split("\n")) as $liste
        | .data.voiceAccount as $bloc
        | ($ext[0].data.voiceAccount // {}) as $bloc_ext
        | (($ext[0].errors // []) | length > 0 or ($ext[0].data.voiceAccount == null)) as $ext_ko
        | range(0; $liste | length) as $r
        | {
            id: $liste[$r],
            endpoints: (($bloc["s\($r)"].edges) // []),
            appareils: (($bloc["d\($r)"].edges) // []),
            messagerie: ($bloc_ext["m\($r)"] // null),
            webex: ($bloc_ext["w\($r)"] // null),
            ne_pas_deranger: ($bloc_ext["n\($r)"] // null),
            enregistrement: (($bloc_ext["e\($r)"] // []) | first // null),
            etendu_en_erreur: ($etendue == 1 and $ext_ko)
          }' "${travail}/reponse_${n}.json" >> "$fichier_details" 2>/dev/null
done

nb_details=$(wc -l < "$fichier_details")
journal "${nb_details} compte(s) détaillé(s), ${nb_erreurs} lot(s) en erreur"

# ── Écriture de l'instantané ───────────────────────────────────────────────
# Un compte dont le lot a échoué reçoit non_collecte : sans cette marque, sa liste
# d'enregistrements vide le ferait passer pour un poste HS dans toutes les sondes.
fin_epoch=$(date +%s)
fichier_cache="${rep_cache}/${organisation}.json"
fichier_tmp="${fichier_cache}.tmp$$"

jq -n \
    --arg org "$organisation" \
    --arg date "$(date '+%Y-%m-%d %H:%M:%S')" \
    --argjson epoch "$fin_epoch" \
    --argjson duree "$(( fin_epoch - debut_epoch ))" \
    --argjson erreurs "$nb_erreurs" \
    --argjson reprises "$nb_reprises" \
    --argjson etendue "$collecte_etendue" \
    --slurpfile comptes "$fichier_comptes" \
    --slurpfile details "$fichier_details" '
    ( $details | map({ key: .id, value: . }) | from_entries ) as $index
    | {
        collecte: { organisation: $org, date: $date, epoch: $epoch, duree: $duree,
                    erreurs: $erreurs, reprises: $reprises, etendue: ($etendue == 1),
                    comptes: ($comptes | length), detailles: ($details | length) },
        comptes: [ $comptes[]
                   | . + { detail: ($index[.id]
                           // {non_collecte: true, endpoints: [], appareils: [], messagerie: null,
                               webex: null, ne_pas_deranger: null, enregistrement: null}) } ]
      }' > "$fichier_tmp" 2>/dev/null

if [[ ! -s "$fichier_tmp" ]]; then
    rm -f "$fichier_tmp"
    echo "ERREUR - Écriture du cache impossible : ${fichier_cache}"
    exit $STATE_UNKNOWN
fi

# Remplacement atomique : une sonde qui lit pendant la collecte ne voit jamais de fichier tronqué
mv -f "$fichier_tmp" "$fichier_cache"
chmod 644 "$fichier_cache" 2>/dev/null

echo "OK - ${nb_comptes} compte(s) collecté(s), ${nb_details} détaillé(s) en $(( fin_epoch - debut_epoch ))s -> ${fichier_cache}$( (( nb_reprises > 0 )) && echo " (${nb_reprises} lot(s) repris)")$( (( nb_erreurs > 0 )) && echo " (${nb_erreurs} lot(s) en erreur)")"
exit $STATE_OK
