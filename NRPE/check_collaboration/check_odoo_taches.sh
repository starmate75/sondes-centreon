#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_odoo_taches.sh
# Description : Contrôle les actions planifiées d'une base Odoo : en retard, en
#               échec répété ou désactivées, et courriels sortants bloqués
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_odoo_taches.sh <site> [-p <n>] [-H] [-k] [-b <valeur>]
#               [-w <n>] [-c <n>] [-m <n>] [-x <valeur>] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Factures récurrentes, relances, relevés bancaires, courriels : Odoo fait tout
# par actions planifiées. Si ses processus cron sont arrêtés (max_cron_threads
# = 0, mauvais réglage après un déménagement), l'interface reste parfaite et
# plus rien ne part.
#
# Contrôles :
#   - base ou serveur injoignable → CRITICAL ; compte refusé → UNKNOWN
#   - action planifiée en retard de ≥ -w / -c minutes (défaut 30 / 240)
#   - action en échec répété (Odoo 18 et suivants) → WARNING
#   - courriels sortants en échec ≥ -m (défaut 1) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/odoo_credentials.conf) :
# Compte administrateur technique ; une clé d'API remplace le mot de passe :
#   ODOO_USER="..."
#   ODOO_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_odoo_taches.sh 192.0.2.10
#
#   Base nommée :
#   ./check_odoo_taches.sh odoo.exemple.fr -b entreprise -C /etc/centreon/odoo.conf
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_odoo_taches.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=443
https=1
insecure=0
base=""
retard_warning=30
retard_critical=240
courriels=1
exclusion=""
fichier_creds="/etc/centreon/odoo_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <site> [options]

  <site>  Nom du serveur Odoo (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -b  Nom de la base (obligatoire)
  -w  Retard d'une action planifiée avant WARNING, en minutes (défaut 30)
  -c  Retard d'une action planifiée avant CRITICAL, en minutes (défaut 240)
  -m  Courriels sortants en échec avant WARNING (défaut 1)
  -x  Expression régulière des actions à ignorer, sur leur nom
  -C  Fichier d'identifiants (défaut /etc/centreon/odoo_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkb:w:c:m:x:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        b) base="$OPTARG" ;;
        w) retard_warning="$OPTARG" ;;
        c) retard_critical="$OPTARG" ;;
        m) courriels="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port retard_warning retard_critical courriels delai; do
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
for variable in ODOO_USER ODOO_PASS; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Odoo tâches ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
perfdata=""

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
        echo "CRITICAL - ${prefixe} : injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $CRITICAL
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), identifiants à vérifier"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, port, chemin ou version à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $CRITICAL ;;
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
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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

[[ -z "$base" ]] && { echo "UNKNOWN - Nom de la base manquant (option -b)"; exit $UNKNOWN; }
# Appel JSON-RPC ; le mot de passe passe par l'entrée standard, jamais par les arguments
# $1 : variable à remplir ; $2 : service ; $3 : méthode ; $4 : arguments JSON
executer() {
    local demande_rpc
    demande_rpc=$(ODOO_PASS="$ODOO_PASS" jq -cn --arg s "$2" --arg m "$3" --argjson a "$4" '{jsonrpc: "2.0", method: "call", params: {service: $s, method: $m, args: ($a | map(if . == "@MOT_DE_PASSE@" then env.ODOO_PASS else . end))}}')
    appel_json "/jsonrpc" "$1" "" -H 'Content-Type: application/json' --data-binary @- <<< "$demande_rpc"
    [[ "$(jq -r 'has("error")' <<< "${!1}")" == "true" ]] || return 0
    local motif_rpc
    motif_rpc=$(jq -r '.error.data.message // .error.message' <<< "${!1}" | tr '\n|' ' /' | cut -c1-140)
    case $motif_rpc in
        *"does not exist"*|*"connect"*) echo "CRITICAL - ${prefixe} : base ${base} inaccessible (${motif_rpc})"; exit $CRITICAL ;;
        *) echo "UNKNOWN - ${prefixe} : demande refusée (${motif_rpc})"; exit $UNKNOWN ;;
    esac
}
executer reponse common login "$(jq -cn --arg b "$base" --arg u "$ODOO_USER" '[$b, $u, "@MOT_DE_PASSE@"]')"
compte=$(jq -r '.result // empty | numbers' <<< "$reponse")
[[ -z "$compte" ]] && { echo "UNKNOWN - ${prefixe} : compte refusé par la base ${base}"; exit $UNKNOWN; }
# $1 : variable ; $2 : modèle ; $3 : méthode ; $4 : arguments ; $5 : options
modele_odoo() {
    executer "$1" object execute_kw "$(jq -cn --arg b "$base" --argjson u "$compte" --arg m "$2" --arg f "$3" --argjson a "$4" --argjson o "$5" '[$b, $u, "@MOT_DE_PASSE@", $m, $f, $a, $o]')"
}
modele_odoo reponse ir.cron fields_get '[["failure_count"]]' '{}'
champs='["name","nextcall"]'
[[ "$(jq -r '.result | has("failure_count")' <<< "$reponse")" == "true" ]] && champs='["name","nextcall","failure_count"]'
modele_odoo actions ir.cron search_read '[[["active","=",true]]]' "{\"fields\":${champs}}"
total=0; en_retard=0; pire=0; en_echec=0
while IFS="$SEP" read -r nom retard echecs; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    (( echecs > 0 )) && { en_echec=$((en_echec + 1)); signaler $WARNING "action « ${nom} » en échec ${echecs} fois de suite"; }
    (( retard > pire )) && pire=$retard
    (( retard >= ${retard_warning%.*} )) && en_retard=$((en_retard + 1))
    comparer "$retard" "$retard_warning" "$retard_critical" "action « ${nom} » en retard de $(duree $((retard * 60)))"
# nextcall est en UTC, sans fuseau
done < <(jq -r '.result[] | [.name, ([(now - (.nextcall | strptime("%Y-%m-%d %H:%M:%S") | mktime)) / 60 | floor, 0] | max), .failure_count // 0] | map(tostring) | join("\u001f")' <<< "$actions")
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune action planifiée visible, droits insuffisants"; exit $UNKNOWN; }
echecs_courriels=0
# Base sans module de messagerie : le modèle mail.mail n'existe pas
modele_odoo reponse ir.model search_count '[[["model","=","mail.mail"]]]' '{}'
if [[ "$(jq -r '.result // 0' <<< "$reponse")" != "0" ]]; then
    modele_odoo reponse mail.mail search_count '[[["state","=","exception"]]]' '{}'
    echecs_courriels=$(jq -r '.result // 0' <<< "$reponse")
fi
comparer "$echecs_courriels" "$courriels" "" "${echecs_courriels} courriel(s) sortant(s) en échec"
mesure actions "$total"
mesure actions_en_retard "$en_retard" "" 1
mesure retard_maximal "$pire" min "$retard_warning" "$retard_critical"
mesure actions_en_echec "$en_echec" "" 1
mesure courriels_en_echec "$echecs_courriels" "" "$courriels"
conclure "${total} action(s) planifiée(s), retard maximal ${pire} min, ${echecs_courriels} courriel(s) en échec"
