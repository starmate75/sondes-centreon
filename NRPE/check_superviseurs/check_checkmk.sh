#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_checkmk.sh
# Description : Surveille un site Checkmk par son API REST : changements jamais
#               activés, services figés et version
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_checkmk.sh <ip> [-p <n>] [-S] [-k] [-s <valeur>]
#               [-a <n>] [-f <n>] [-w <n>] [-c <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Dans Checkmk, une modification n'existe pas tant qu'elle n'est pas activée :
# l'hôte ajouté par un collègue apparaît dans la configuration et n'est
# surveillé par personne.
#
# Un compte d'automatisation au rôle « guest » lit l'état des services ; la
# lecture des changements en attente demande les droits de configuration.
#
# Contrôles :
#   - API injoignable ou site arrêté → CRITICAL
#   - Changement en attente d'activation depuis plus de -a heures → WARNING
#   - Services figés, sans résultat depuis -f intervalles, en part du total
#
# Fichier d'identifiants (-C, défaut /etc/centreon/checkmk_credentials.conf) :
#   CHECKMK_UTILISATEUR="supervision"
#   CHECKMK_SECRET="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_checkmk.sh 192.0.2.10
#
#   Site nommé, en HTTPS :
#   ./check_checkmk.sh 192.0.2.10 -S -p 443 -s production
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_checkmk.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=80
https=0
insecure=0
site="cmk"
attente=24
fraicheur=3
figes_warn=5
figes_crit=20
fichier_creds="/etc/centreon/checkmk_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Checkmk (premier argument)
  -p  Port (défaut 80)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -s  Nom du site (défaut cmk)
  -a  Âge du plus ancien changement non activé en heures, WARNING (défaut 24)
  -f  Intervalles de contrôle manqués avant de dire un service figé (défaut 3)
  -w  Services figés en %, WARNING (défaut 5)
  -c  Services figés en %, CRITICAL (défaut 20)
  -C  Fichier d'identifiants (défaut /etc/centreon/checkmk_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Sks:a:f:w:c:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        s) site="$OPTARG" ;;
        a) attente="$OPTARG" ;;
        f) fraicheur="$OPTARG" ;;
        w) figes_warn="$OPTARG" ;;
        c) figes_crit="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port attente fraicheur figes_warn figes_crit delai; do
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
for variable in CHECKMK_UTILISATEUR CHECKMK_SECRET; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Checkmk ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Retient la valeur $2 de la clé $1 d'un passage à l'autre. Range dans
# « ancienne » la valeur précédente si elle a changé depuis moins de « fenetre »
# minutes, sinon une chaîne vide
changement() {
    local cle_vue valeur_vue avant_vue date_vue reste_vu
    ancienne=""
    while IFS="$SEP" read -r cle_vue valeur_vue avant_vue date_vue; do
        [[ "$cle_vue" == "$1" ]] || continue
        if [[ "$valeur_vue" != "$2" ]]; then avant_vue=$valeur_vue; date_vue=$(date +%s); fi
        [[ -n "$avant_vue" ]] && (( $(date +%s) - ${date_vue:-0} <= fenetre * 60 )) && ancienne=$avant_vue
        reste_vu="${avant_vue}${SEP}${date_vue}"
    done < <(cat "$fichier_memoire" 2>/dev/null)
    memoires+=("$1${SEP}$2${SEP}${reste_vu:-${SEP}}")
}

# Écrit les valeurs retenues par changement
memoriser() {
    local provisoire
    provisoire=$(mktemp "${fichier_memoire}.XXXXXX" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : écriture impossible dans $(dirname "$fichier_memoire")"; exit $UNKNOWN; }
    printf '%s\n' "${memoires[@]}" > "$provisoire"
    mv -f "$provisoire" "$fichier_memoire"
}

# Part de $1 dans $2, en pourcentage à une décimale
pourcent() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", (b > 0) ? a * 100 / b : 0 }'
}

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Fonction jq : âge d'une date ISO 8601, en secondes. jq 1.6 se décale d'une
# heure en été si le fuseau n'est pas UTC
export TZ=UTC
readonly DATES='def instant: (capture("^(?<j>[0-9]{4}-[0-9]{2}-[0-9]{2})([T ](?<h>[0-9]{2}:[0-9]{2})(?<s>:[0-9]{2})?([.][0-9]+)?)? ?(Z|UTC|(?<g>[+-])(?<o>[0-9]{2}):?(?<m>[0-9]{2}))?$") | ((.j + "T" + (.h // "00:00") + (.s // ":00") + "Z") | fromdateiso8601) - (if .g then ((.o | tonumber) * 3600 + (.m | tonumber) * 60) * (if .g == "+" then 1 else -1 end) else 0 end)); def age: (now - instant) | floor;'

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
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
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

entete_curl "Authorization: Bearer ${CHECKMK_UTILISATEUR} ${CHECKMK_SECRET}"

base_url+="/${site}/check_mk/api/1.0"
# Un site arrêté laisse Apache répondre 503 à sa place
appel_json /version version
IFS="$SEP" read -r numero edition < <(jq -r '[.versions.checkmk // "", .edition // ""] | join("\u001f")' <<< "$version")
wait $! || lecture_ratee
[[ -z "$numero" ]] && lecture_ratee
appel_json "/domain-types/activation_run/collections/pending_changes" changements "403"
if [[ "$code_http" == "403" ]]; then attente_vue="changements en attente illisibles avec ce compte"
else
    IFS="$SEP" read -r nombre plus_vieux auteur < <(jq -r "$DATES"'.value | if type != "array" then error("forme") else . end | [length, (map(.time | age) | max // 0), (min_by(.time) | .user_id // "")] | map(tostring) | join("\u001f")' <<< "$changements")
    wait $! || lecture_ratee
    attente_vue="${nombre} changement(s) en attente"
    if [[ -n "$attente" ]] && (( nombre > 0 && plus_vieux > ${attente%.*} * 3600 )); then
        signaler $WARNING "${nombre} changement(s) non activé(s), le plus ancien de ${auteur} depuis $(duree "$plus_vieux")"
    fi
    mesure changements_en_attente "$nombre"
fi
appel_json "/domain-types/service/collections/all" services "" -G --data-urlencode "columns=staleness" --data-urlencode "columns=state" --data-urlencode "columns=has_been_checked"
# Un service neuf, jamais contrôlé, a une fraîcheur sans signification
IFS="$SEP" read -r total figes enpanne neufs < <(jq -r --argjson f "$fraicheur" '.value | if type != "array" then error("forme") else . end | [length, (map(select(.extensions.has_been_checked == 1 and .extensions.staleness >= $f)) | length), (map(select(.extensions.state != 0)) | length), (map(select(.extensions.has_been_checked == 0)) | length)] | map(tostring) | join("\u001f")' <<< "$services")
wait $! || lecture_ratee
part=$(pourcent "$figes" "$total")
comparer "$part" "$figes_warn" "$figes_crit" "${figes} service(s) figé(s) sur ${total}, soit ${part} %"
mesure services_figes "$part" % "$figes_warn" "$figes_crit"
mesure services "$total"
mesure services_en_anomalie "$enpanne"
mesure jamais_controles "$neufs"
conclure "Checkmk ${numero} (${edition}), ${total} service(s) visibles dont ${neufs} jamais contrôlé(s), ${attente_vue}"
