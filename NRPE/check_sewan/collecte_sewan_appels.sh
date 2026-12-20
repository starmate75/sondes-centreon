#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : collecte_sewan_appels.sh
# Description : Collecteur des journaux d'appels Sewan. Le détail par statut
#               (rejetés, occupés, annulés, renvoyés vers la messagerie) et la
#               qualité audio (MOS) n'existent que dans les CDR unitaires : les
#               rapatrier une fois par fenêtre puis agréger évite que les sondes
#               d'appels refassent chacune la même collecte. Le compte d'API
#               est un compte de service sans identité : callLogs.list ne
#               répond qu'identité par identité, les CDR sont donc demandés pour
#               chaque compte VoIP de l'organisation (filiales comprises). Un
#               appel de groupe produit une ligne par agent sollicité — MISSED
#               chez ceux qui ne décrochent pas — et un appel interne une ligne
#               par extrémité : les lignes sont regroupées par identifiant
#               d'appel avant tout comptage. Dépose un instantané agrégé lu par
#               check_sewan_appels, check_sewan_appels_echoues,
#               check_sewan_appels_manques, check_sewan_appels_annules,
#               check_sewan_appels_renvoyes et check_sewan_appels_qualite_mos.
# Date        : 2026-08-31
# Version     : 3.3
# Usage       : ./collecte_sewan_appels.sh [-o <organizationId>] [-m <minutes>] [-C <conf>] [-d <rep>] [-L <n>] [-p <max>] [-P <n>] [-v]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Agrégation des 30 dernières minutes, organisation du fichier de credentials :
#   ./collecte_sewan_appels.sh
#
#   Fenêtre d'une heure, 8 comptes interrogés en parallèle :
#   ./collecte_sewan_appels.sh -m 60 -P 8
#
#   --- Planification : crontab de centreon-engine, éditée depuis root ---
#   crontab -u centreon-engine -e
#   */5 * * * * /usr/lib/centreon/plugins/collecte_sewan_appels.sh -m 30 -P 6 -C /etc/centreon/sewan_credentials.conf -d /var/lib/centreon/sewan 2>&1 | logger -t collecte_sewan_appels
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly TIMEOUT_DEFAUT=60
readonly FENETRE_DEFAUT=30
readonly LIMITE_PAGE_DEFAUT=200
readonly MAX_PAGES_DEFAUT=20
readonly PARALLELISME_DEFAUT=4
readonly LIMITE_PAGE_COMPTES=100
# Échelle ITU-T P.800 : au-dessous de 3.6 la gêne devient perceptible.
readonly SEUIL_MOS=3.6
readonly STATE_OK=0
readonly STATE_UNKNOWN=3

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-m <minutes>] [-C <conf>] [-d <rep>] [-L <n>] [-p <max>] [-P <n>] [-v]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -m  Fenêtre d'observation en minutes (défaut: ${FENETRE_DEFAUT})"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -d  Répertoire du cache (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -L  Nombre de CDR par page (défaut: ${LIMITE_PAGE_DEFAUT})"
    echo "  -p  Nombre maximum de pages par compte (défaut: ${MAX_PAGES_DEFAUT})"
    echo "  -P  Nombre de comptes interrogés en parallèle (défaut: ${PARALLELISME_DEFAUT})"
    echo "  -t  Timeout des appels API en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -v  Mode verbeux"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Sortie : <rep>/appels.json"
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
rep_cache="$REP_CACHE_DEFAUT"
organisation=""
timeout_api="$TIMEOUT_DEFAUT"
fenetre_min="$FENETRE_DEFAUT"
limite_page="$LIMITE_PAGE_DEFAUT"
max_pages="$MAX_PAGES_DEFAUT"
parallelisme="$PARALLELISME_DEFAUT"
verbeux=0

while getopts "o:m:C:d:L:p:P:t:vh" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        m) fenetre_min="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        d) rep_cache="${OPTARG%/}" ;;
        L) limite_page="$OPTARG" ;;
        p) max_pages="$OPTARG" ;;
        P) parallelisme="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        v) verbeux=1 ;;
        h) afficher_aide ;;
        *) echo "Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

journal() { (( verbeux == 1 )) && echo "[$(date '+%H:%M:%S')] $*"; return 0; }

for reglage in fenetre_min limite_page max_pages parallelisme; do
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

travail=$(mktemp -d "${TMPDIR:-/tmp}/sewan_appels.XXXXXX") || {
    echo "ERREUR - Répertoire de travail non créable"
    exit $STATE_UNKNOWN
}
trap 'rm -rf "$travail"' EXIT

readonly REQ_COMPTES='query($org: UUID!, $type: VoiceAccountType!, $p: Pagination) {
  voiceAccount {
    getVoiceAccounts(organizationId: $org, voiceAccountType: $type, pagination: $p) {
      edges { identityId }
      pageInfo { nbPage }
    }
  }
}'

readonly REQ_CDR='query($debut: String, $fin: String, $identite: UUID, $p: Pagination) {
  callLogs {
    list(startDate: $debut, endDate: $fin, identityId: $identite, pagination: $p) {
      edges { id date type status duration ringTime mos to }
      pageInfo { nbPage }
    }
  }
}'

# Sans fuseau, l'API lit les bornes en UTC : une heure locale décalerait la
# fenêtre dans le futur et la collecte renverrait zéro appel sans erreur.
# La borne de fin n'est appliquée qu'au jour près : la fenêtre est refiltrée ici.
debut_utc=$(date -u -d "${fenetre_min} minutes ago" '+%Y-%m-%dT%H:%M:%SZ')
fin_utc=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
debut_epoch=$(date +%s)

# Envoie une requête GraphQL ; une réponse illisible est retentée une fois,
# les rafales de requêtes renvoyant ponctuellement une page d'erreur non JSON.
interroger() {
    local requete="$1" variables="$2" fichier_sortie="$3" essai
    local fichier_corps="${fichier_sortie}.corps"
    jq -nc --arg q "$requete" --argjson v "$variables" '{query:$q, variables:$v}' > "$fichier_corps"
    for essai in 1 2; do
        curl -s --max-time "$timeout_api" --connect-timeout 5 \
            "${entetes_auth[@]}" \
            -H "Content-Type: application/json" \
            -X POST --data-binary "@${fichier_corps}" \
            "$SEWAN_URL_API" > "$fichier_sortie" 2>/dev/null
        echo $? > "${fichier_sortie}.code"
        jq -e . "$fichier_sortie" &>/dev/null && break
        (( essai == 1 )) && sleep 1
    done
    rm -f "$fichier_corps"
}

ERREUR_GQL=""
verifier() {
    local fichier="$1" code_curl code_gql message cause
    ERREUR_GQL=""
    code_curl=$(cat "${fichier}.code" 2>/dev/null)
    [[ "$code_curl" =~ ^[0-9]+$ ]] || code_curl=1
    if (( code_curl != 0 )) || [[ ! -s "$fichier" ]]; then
        ERREUR_GQL="API Sewan injoignable (curl exit: ${code_curl} - $(traduire_erreur_curl "$code_curl"))"
        return 3
    fi
    if ! jq -e . "$fichier" &>/dev/null; then
        ERREUR_GQL="Réponse non JSON de l'API Sewan"
        return 1
    fi
    code_gql=$(jq -r '.errors[0].extensions.code // empty' "$fichier" 2>/dev/null)
    message=$(jq -r '.errors[0].message // empty' "$fichier" 2>/dev/null)
    if [[ "$code_gql" == "UNAUTHENTICATED" || "$code_gql" == "FORBIDDEN" ]]; then
        ERREUR_GQL="Accès Sewan refusé (${code_gql}) : ${message}"
        return 3
    fi
    if [[ -n "$message" ]]; then
        # Le message des erreurs internes Sewan est générique ou réduit à un
        # horodatage : la cause réelle est dans extensions.errors.
        cause=$(jq -r '.errors[0].extensions.errors[0]?
            | .debug_message // .external.errors[0].debug_message // .title // empty' "$fichier" 2>/dev/null)
        ERREUR_GQL="Erreur GraphQL Sewan : ${cause:-$message}"
        return 1
    fi
    return 0
}

# ── Identités des comptes VoIP (la racine inclut les filiales) ─────────────
fichier_identites="${travail}/identites.txt"
: > "$fichier_identites"
types_absents=0
for type_compte in CENTREX AML; do
    page=1
    nb_pages=1
    while (( page <= nb_pages )); do
        vars=$(jq -nc --arg org "$organisation" --arg t "$type_compte" --argjson page "$page" \
            --argjson limit "$LIMITE_PAGE_COMPTES" '{org:$org, type:$t, p:{page:$page, limit:$limit}}')
        interroger "$REQ_COMPTES" "$vars" "${travail}/comptes.json"
        verifier "${travail}/comptes.json"
        code_verif=$?
        if (( code_verif == 3 )); then
            echo "ERREUR - ${ERREUR_GQL}"
            exit $STATE_UNKNOWN
        fi
        if (( code_verif != 0 )); then
            journal "type ${type_compte} : comptes indisponibles (${ERREUR_GQL})"
            (( types_absents++ ))
            break
        fi
        jq -r '.data.voiceAccount.getVoiceAccounts.edges[]?.identityId // empty' "${travail}/comptes.json" >> "$fichier_identites"
        nb_pages=$(jq -r '.data.voiceAccount.getVoiceAccounts.pageInfo.nbPage // 1' "${travail}/comptes.json" 2>/dev/null)
        [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
        (( page++ ))
    done
done
sort -u -o "$fichier_identites" "$fichier_identites"
nb_identites=$(grep -c . "$fichier_identites")
journal "${nb_identites} identité(s) à interroger, fenêtre ${debut_utc} → ${fin_utc}"

if (( nb_identites == 0 )); then
    echo "ERREUR - Aucun compte VoIP exploitable pour l'organisation ${etiquette_org}${ERREUR_GQL:+ (${ERREUR_GQL})}"
    exit $STATE_UNKNOWN
fi

# ── CDR identité par identité ──────────────────────────────────────────────
# Chaque identité est paginée dans son propre processus : les pages d'une même
# identité restent séquentielles, les identités avancent en parallèle.
collecter_identite() {
    local identite="$1" rang="$2" page=1 nb_pages=1 vars fichier
    : > "${travail}/lignes_${rang}.ndjson"
    while (( page <= nb_pages && page <= max_pages )); do
        vars=$(jq -nc --arg d "$debut_utc" --arg f "$fin_utc" --arg i "$identite" \
            --argjson page "$page" --argjson limit "$limite_page" \
            '{debut:$d, fin:$f, identite:$i, p:{page:$page, limit:$limit}}')
        fichier="${travail}/cdr_${rang}_${page}.json"
        interroger "$REQ_CDR" "$vars" "$fichier"
        if ! verifier "$fichier"; then
            echo "$ERREUR_GQL" > "${travail}/erreur_${rang}.txt"
            return
        fi
        jq -c '.data.callLogs.list.edges[]?' "$fichier" >> "${travail}/lignes_${rang}.ndjson" 2>/dev/null
        nb_pages=$(jq -r '.data.callLogs.list.pageInfo.nbPage // 1' "$fichier" 2>/dev/null)
        [[ "$nb_pages" =~ ^[0-9]+$ ]] || nb_pages=1
        (( page++ ))
    done
    (( nb_pages > max_pages )) && touch "${travail}/tronque_${rang}"
    return 0
}

actifs=0
rang=0
while read -r identite; do
    collecter_identite "$identite" "$rang" &
    (( actifs++ ))
    if (( actifs >= parallelisme )); then
        wait -n
        (( actifs-- ))
    fi
    (( rang++ ))
done < "$fichier_identites"
wait

nb_identites_ko=$(find "$travail" -maxdepth 1 -name 'erreur_*.txt' | wc -l)
tronque=0
[[ -n "$(find "$travail" -maxdepth 1 -name 'tronque_*' -print -quit)" ]] && tronque=1
if (( nb_identites_ko > 0 )); then
    journal "${nb_identites_ko} identité(s) en erreur : $(cat "${travail}"/erreur_*.txt | sort | uniq -c | head -3 | tr '\n' ' ')"
fi
if (( nb_identites_ko == nb_identites )); then
    echo "ERREUR - Journaux d'appels inaccessibles pour les ${nb_identites} identité(s) : $(head -1 "$(find "$travail" -maxdepth 1 -name 'erreur_*.txt' -print -quit)")"
    exit $STATE_UNKNOWN
fi

fichier_lignes="${travail}/lignes.ndjson"
cat "${travail}"/lignes_*.ndjson > "$fichier_lignes" 2>/dev/null
nb_lignes=$(wc -l < "$fichier_lignes")
journal "${nb_lignes} ligne(s) de CDR rapatriée(s)"

fin_epoch=$(date +%s)
fichier_cache="${rep_cache}/appels.json"
fichier_tmp="${fichier_cache}.tmp$$"

# Statut retenu pour un appel vu par plusieurs identités : le plus significatif.
# Un décroché prime sur tout, y compris sur les MISSED des agents qui n'ont pas
# répondu. Les statuts TRANSFERRED* ne sont pas des transferts : Sewan les pose sur
# la jambe de renvoi (code OUT-VIAREDIR), vers la messagerie (to = VOICEMAIL) ou vers
# un numéro, sur non-réponse (NO_ANSWER), indisponibilité (UNAVAILABLE) ou d'office.
jq -n \
    --arg date "$(date '+%Y-%m-%d %H:%M:%S')" \
    --arg debut "$debut_utc" \
    --arg fin "$fin_utc" \
    --argjson epoch "$fin_epoch" \
    --argjson duree "$(( fin_epoch - debut_epoch ))" \
    --argjson fenetre "$fenetre_min" \
    --argjson tronque "$tronque" \
    --argjson identites "$nb_identites" \
    --argjson identites_ko "$nb_identites_ko" \
    --argjson lignes "$nb_lignes" \
    --argjson seuil_mos "$SEUIL_MOS" '
    def rang_statut:
      {"RECEIVED": 1, "TRANSFERRED_UNAVAILABLE": 2, "TRANSFERRED_NO_ANSWER": 3, "TRANSFERRED": 4,
       "CANCELED": 5, "REJECTED": 6, "BUSY": 7, "USER_NOT_FOUND": 8,
       "MISSED": 9, "EMITTED": 10}[.] // 50;
    def sans_fraction: sub("\\.[0-9]+"; "");
    [ inputs | select(((.date // "") | sans_fraction) >= $debut and ((.date // "") | sans_fraction) <= $fin) ]
    | group_by(.id)
    | map({
        types: ([.[].type] | unique),
        statut: ([.[].status // "UNKNOWN"] | sort_by(rang_statut) | first),
        renvoi: ([.[] | select((.status // "") | startswith("TRANSFERRED")) | .to // ""] | first),
        duree: ([.[].duration // 0] | max),
        attente: ([.[].ringTime // 0] | max),
        mos: ([.[].mos | select(. != null and . > 0)] | min)
      })
    | . as $appels
    | {
        collecte: { date: $date, epoch: $epoch, duree: $duree, fenetre_min: $fenetre,
                    debut: $debut, fin: $fin, appels_lus: ($appels | length),
                    lignes_cdr: $lignes, identites: $identites, identites_en_erreur: $identites_ko,
                    tronque: ($tronque == 1) },
        totaux: {
          total: ($appels | length),
          entrants: ([$appels[] | select(.types == ["IN"])] | length),
          sortants: ([$appels[] | select(.types == ["OUT"])] | length),
          internes: ([$appels[] | select(.types | length > 1)] | length),
          duree_totale: ([$appels[].duree] | add // 0),
          duree_moyenne: (if ($appels | length) > 0 then ([$appels[].duree] | add) / ($appels | length) else 0 end),
          attente_moyenne: (if ($appels | length) > 0 then ([$appels[].attente] | add) / ($appels | length) else 0 end)
        },
        statuts: ($appels | group_by(.statut) | map({key: .[0].statut, value: length}) | from_entries),
        # MISSED et CANCELED ne concernent que les appels recus : un taux calcule sur le
        # total dilue le signal avec les appels sortants et internes, et un magasin dont
        # la moitie des appels entrants restent sans reponse passe sous le seuil.
        statuts_par_sens: {
          entrants: ([$appels[] | select(.types == ["IN"])] | group_by(.statut) | map({key: .[0].statut, value: length}) | from_entries),
          sortants: ([$appels[] | select(.types == ["OUT"])] | group_by(.statut) | map({key: .[0].statut, value: length}) | from_entries),
          internes: ([$appels[] | select(.types | length > 1)] | group_by(.statut) | map({key: .[0].statut, value: length}) | from_entries)
        },
        mos: ([$appels[].mos | select(. != null)] as $m
              | { mesures: ($m | length),
                  moyenne: (if ($m | length) > 0 then ($m | add) / ($m | length) else null end),
                  minimum: ($m | min),
                  sous_seuil: ([$m[] | select(. < $seuil_mos)] | length),
                  seuil: $seuil_mos })
      }' < "$fichier_lignes" > "$fichier_tmp" 2>/dev/null

if [[ ! -s "$fichier_tmp" ]]; then
    rm -f "$fichier_tmp"
    echo "ERREUR - Agrégation des appels impossible : ${fichier_cache}"
    exit $STATE_UNKNOWN
fi

# Remplacement atomique : une sonde qui lit pendant la collecte ne voit jamais de fichier tronqué
mv -f "$fichier_tmp" "$fichier_cache"
chmod 644 "$fichier_cache" 2>/dev/null

nb_appels=$(jq -r '.totaux.total' "$fichier_cache")
echo "OK - ${nb_appels} appel(s) sur ${fenetre_min} min (${nb_lignes} ligne(s) de CDR, ${nb_identites} identité(s), ${nb_identites_ko} en erreur) en $(( fin_epoch - debut_epoch ))s -> ${fichier_cache}$( (( tronque == 1 )) && echo " (partiel : plafond de ${max_pages} pages par compte)")"
exit $STATE_OK
