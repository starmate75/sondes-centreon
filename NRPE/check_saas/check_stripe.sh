#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_stripe.sh
# Description : Surveille un compte Stripe : webhooks désactivés ou en échec,
#               virements refusés, litiges à traiter, encaissement suspendu
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_stripe.sh [-u <valeur>] [-x <valeur>] [-f <n>] [-j <n>]
#               [-w <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Stripe désactive un webhook après plusieurs jours d'échecs : les clients
# paient, mais les commandes ne partent plus. Un litige resté sans réponse est
# perdu d'office.
#
# Pour la part de paiements refusés, voir check_stripe_paiements.sh.
#
# Contrôles :
#   - encaissement ou virements suspendus sur le compte → CRITICAL
#   - webhook désactivé → CRITICAL ; virement refusé depuis moins de -j jours →
#     CRITICAL
#   - litige attendant une réponse → WARNING
#   - événements non livrés sur -f heures ≥ -w (défaut 1) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/stripe_credentials.conf) :
# Clé restreinte, en lecture seule sur Events, Webhook Endpoints, Payouts,
# Disputes et Accounts :
#   STRIPE_CLE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tolérer quelques événements en attente :
#   ./check_stripe.sh -w 10 -f 6
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_stripe.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://api.stripe.com"
relais=""
fenetre=24
jours=7
evenements_max=1
fichier_creds="/etc/centreon/stripe_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut https://api.stripe.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -f  Durée observée pour les événements non livrés, en heures (défaut 24)
  -j  Ancienneté maximale d'un virement refusé, en jours (défaut 7)
  -w  Événements non livrés avant WARNING (défaut 1)
  -C  Fichier d'identifiants (défaut /etc/centreon/stripe_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

while getopts "u:x:f:j:w:C:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        w) evenements_max="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in fenetre jours evenements_max delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi
[[ -n "${STRIPE_CLE:-}" ]] || { echo "UNKNOWN - STRIPE_CLE absent de ${fichier_creds}"; exit $UNKNOWN; }

base_url="${url%/}"
prefixe="Stripe"
options_curl=(-L --compressed --max-redirs 3 -A "sonde-supervision")
[[ -n "$relais" ]] && options_curl+=(--proxy "$relais")
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=(); critiques_vus=0
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Ajoute un en-tête HTTP à la configuration curl : le secret n'apparaît jamais
# dans la liste des processus
entete_curl() {
    local texte=${1//\\/\\\\}
    printf 'header = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
}

# Interroge une route et range le corps dans la variable nommée $2 ; code HTTP
# dans code_http. Appelée hors sous-shell pour que ses exit terminent la sonde.
# $3 : codes HTTP tolérés en plus de 200 ; ensuite : arguments curl
appel() {
    local contenu_appel retour_appel reste_appel=$((BUDGET - SECONDS))
    (( reste_appel < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    (( reste_appel > delai )) && reste_appel=$delai
    contenu_appel=$(curl -s -S --max-time "$reste_appel" "${options_curl[@]}" -w '\n%{http_code}' "${@:4}" "${base_url}$1" 2>&1)
    retour_appel=$?
    if (( retour_appel != 0 )); then
        echo "UNKNOWN - ${prefixe} : source injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $UNKNOWN
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    # Une page d'erreur HTML n'apprend rien : seul son titre est gardé
    if [[ "$contenu_appel" == *"<html"* ]]; then contenu_appel=$(tr '\n' ' ' <<< "$contenu_appel" | sed -n 's:.*<title>\([^<]*\)</title>.*:\1:p'); fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403|429) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), identifiants ou quota à vérifier"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, argument ou droits à vérifier"; exit $UNKNOWN ;;
        *) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $UNKNOWN ;;
    esac
}

# Comme appel, mais exige une réponse JSON
appel_json() {
    appel "$@"
    jq -e 'type' <<< "${!2}" >/dev/null 2>&1 && return 0
    echo "UNKNOWN - ${prefixe} : réponse illisible sur ${1%%\?*} (JSON attendu)"
    exit $UNKNOWN
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING. Les CRITICAL passent en tête de la sortie, qui
# n'affiche que les dix premiers problèmes
signaler() {
    local -a gravites=(0 1 3 2)
    (( gravites[$1] > gravites[etat] )) && etat=$1
    if (( $1 == CRITICAL )); then
        problemes=("${problemes[@]:0:critiques_vus}" "$2" "${problemes[@]:critiques_vus}")
        critiques_vus=$((critiques_vus + 1))
    else
        problemes+=("$2")
    fi
}

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets (emoji) sont retirés : la base Centreon
# en utf8mb3 refuserait la sortie entière
conclure() {
    local -a noms=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

entete_curl "Authorization: Bearer ${STRIPE_CLE}"

appel_json /v1/account compte
IFS="$SEP" read -r encaisse vire motif < <(jq -r '[.charges_enabled, .payouts_enabled, (.requirements.disabled_reason // "")] | map(tostring) | join("\u001f")' <<< "$compte")
wait $! || lecture_ratee
[[ "$encaisse" == "false" ]] && signaler $CRITICAL "encaissement suspendu${motif:+ (${motif})}"
[[ "$vire" == "false" ]] && signaler $CRITICAL "virements suspendus${motif:+ (${motif})}"
appel_json '/v1/webhook_endpoints?limit=100' webhooks
actifs=0
while IFS="$SEP" read -r adresse statut; do
    [[ -z "$adresse" ]] && continue
    if [[ "$statut" == "enabled" ]]; then actifs=$((actifs + 1)); else signaler $CRITICAL "webhook désactivé : ${adresse}"; fi
done < <(jq -r '.data[] | [.url, .status] | join("\u001f")' <<< "$webhooks")
wait $! || lecture_ratee
appel_json "/v1/events?delivery_success=false&limit=100&created%5Bgte%5D=$(($(date +%s) - ${fenetre%.*} * 3600))" evenements
IFS="$SEP" read -r en_attente suite genres < <(jq -r '[(.data | length), .has_more, ([.data[].type] | unique | .[0:3] | join(", "))] | map(tostring) | join("\u001f")' <<< "$evenements")
wait $! || lecture_ratee
[[ "$suite" == "true" ]] && genres+=", au moins"
comparer "$en_attente" "$evenements_max" "" "${en_attente} événement(s) non livré(s) en ${fenetre} h (${genres})"
appel_json "/v1/payouts?status=failed&limit=100&created%5Bgte%5D=$(($(date +%s) - ${jours%.*} * 86400))" virements
refuses=$(jq '.data | length' <<< "$virements")
(( refuses > 0 )) && signaler $CRITICAL "$(jq -r '"\(.data | length) virement(s) refusé(s), le dernier de \(.data[0].amount / 100) \(.data[0].currency | ascii_upcase) (\(.data[0].failure_message // .data[0].failure_code // "sans motif"))"' <<< "$virements")"
appel_json '/v1/disputes?limit=100' litiges
IFS="$SEP" read -r ouverts echeance < <(jq -r '[.data[] | select(.status == "needs_response" or .status == "warning_needs_response")] | [length, ([.[].evidence_details.due_by // empty] | min // "")] | map(tostring) | join("\u001f")' <<< "$litiges")
wait $! || lecture_ratee
(( ouverts > 0 )) && signaler $WARNING "${ouverts} litige(s) sans réponse${echeance:+, à traiter avant le $(date -d "@${echeance}" +%d/%m/%Y)}"
mesure webhooks_actifs "$actifs"
mesure evenements_non_livres "$en_attente" "" "$evenements_max"
mesure virements_refuses "$refuses" "" "" 1
mesure litiges_a_traiter "$ouverts" "" 1
conclure "encaissement et virements actifs, ${actifs} webhook(s) actif(s), aucun litige à traiter"
