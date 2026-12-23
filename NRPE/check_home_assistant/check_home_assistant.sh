#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_home_assistant.sh
# Description : Surveille un serveur Home Assistant : démarrage complet,
#               intégrations en erreur, mises à jour en attente
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_home_assistant.sh <ip> [-p <n>] [-S] [-k] [-w <n>]
#               [-E <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une intégration qui échoue après une mise à jour ne bloque pas Home Assistant
# : ses automatisations cessent simplement de se déclencher, et l'interface
# reste normale.
#
# Jeton d'accès longue durée d'un compte administrateur (Profil > Sécurité) :
# la liste des intégrations n'est rendue qu'à lui.
#
# Contrôles :
#   - Injoignable → CRITICAL ; démarrage inachevé → WARNING
#   - Mode secours ou mode sans échec → CRITICAL : aucune intégration ne tourne
#   - Intégration en échec → CRITICAL ; en attente d'une nouvelle tentative →
#     WARNING ; désactivée à la main → rien
#   - Mises à jour en attente
#
# Fichier d'identifiants (-C, défaut
# /etc/centreon/home_assistant_credentials.conf) :
#   HASS_JETON="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_home_assistant.sh 192.0.2.10
#
#   Intégration connue pour échouer la nuit :
#   ./check_home_assistant.sh 192.0.2.10 -E '^cast/'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_home_assistant.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8123
https=0
insecure=0
maj_warn=5
exclusion=""
fichier_creds="/etc/centreon/home_assistant_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Home Assistant (premier argument)
  -p  Port (défaut 8123)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Mises à jour en attente, WARNING (défaut 5)
  -E  Expression régulière des intégrations à ignorer, « domaine/titre »
  -C  Fichier d'identifiants (défaut
      /etc/centreon/home_assistant_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:E:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) maj_warn="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port maj_warn delai; do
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
[[ -n "${HASS_JETON:-}" ]] || { echo "UNKNOWN - HASS_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Home Assistant ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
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

entete_curl "Authorization: Bearer ${HASS_JETON}"

appel_json /api/config reglages
IFS="$SEP" read -r version situation secours echec < <(jq -r '[.version, .state, (.recovery_mode // false), (.safe_mode // false)] | map(tostring) | join("\u001f")' <<< "$reglages")
wait $! || lecture_ratee
[[ "$version" == "null" || -z "$version" ]] && lecture_ratee
[[ "$secours" == "true" ]] && signaler $CRITICAL "en mode secours : configuration refusée au démarrage"
[[ "$echec" == "true" ]] && signaler $CRITICAL "en mode sans échec : intégrations tierces coupées"
[[ "$situation" == "RUNNING" ]] || signaler $WARNING "démarrage inachevé (${situation})"
appel_json /api/config/config_entries/entry entrees
total=0; en_erreur=0
while IFS="$SEP" read -r domaine titre etat_vu raison; do
    [[ -z "$domaine" ]] && continue
    [[ -n "$exclusion" && "${domaine}/${titre}" =~ $exclusion ]] && continue
    total=$((total + 1))
    texte="${domaine}${titre:+ « ${titre} »}"
    case $etat_vu in
        loaded|not_loaded|setup_in_progress|unload_in_progress) continue ;;
        setup_retry) signaler $WARNING "${texte} : nouvelle tentative en cours${raison:+ (${raison:0:80})}" ;;
        *) signaler $CRITICAL "${texte} en échec${raison:+ (${raison:0:80})}" ;;
    esac
    en_erreur=$((en_erreur + 1))
done < <(jq -r 'if type != "array" then error("forme") else .[] end | select(.disabled_by == null) | [.domain, .title, .state, (.reason // "")] | map(tostring | gsub("[\n\t]"; " ")) | join("\u001f")' <<< "$entrees")
wait $! || lecture_ratee
appel_json /api/states entites
IFS="$SEP" read -r maj noms_maj < <(jq -r '[.[] | select((.entity_id | startswith("update.")) and .state == "on") | (.attributes.title // .attributes.friendly_name // .entity_id)] | [(length | tostring), (.[0:4] | join(", "))] | join("\u001f")' <<< "$entites")
wait $! || lecture_ratee
comparer "$maj" "$maj_warn" "" "${maj} mises à jour en attente : ${noms_maj}"
mesure integrations "$total"
mesure integrations_en_erreur "$en_erreur"
mesure mises_a_jour "$maj" "" "$maj_warn"
conclure "version ${version}, ${total} intégration(s) chargée(s), ${maj} mise(s) à jour en attente"
