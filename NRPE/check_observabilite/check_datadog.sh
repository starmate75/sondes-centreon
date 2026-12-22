#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_datadog.sh
# Description : Remonte dans Centreon l'état des moniteurs Datadog, filtrés par
#               étiquette ou par nom
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_datadog.sh [-u <valeur>] [-x <valeur>] [-g <valeur>]
#               [-n <valeur>] [-N] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Pour une équipe d'exploitation qui garde un seul écran d'alertes quand un
# projet est supervisé par Datadog. Autre région : -u
# https://api.datadoghq.com, https://api.us5.datadoghq.com…
#
# Contrôles :
#   - moniteur en alerte → CRITICAL ; en avertissement → WARNING
#   - moniteur sans données → WARNING, sauf avec -N
#   - moniteur mis en sourdine : ignoré, compté
#
# Fichier d'identifiants (-C, défaut /etc/centreon/datadog_credentials.conf) :
# Clé d'API :
#   DATADOG_CLE="xxxxxxxxxxxx"
# Clé d'application, limitée à monitors_read :
#   DATADOG_APPLICATION="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Production d'une équipe :
#   ./check_datadog.sh -g equipe:web,env:prod
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_datadog.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://api.datadoghq.eu"
relais=""
marqueurs=""
nom=""
sans_donnees=0
fichier_creds="/etc/centreon/datadog_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut
      https://api.datadoghq.eu)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -g  Étiquettes de moniteur exigées, séparées par des virgules, par exemple
      equipe:web,env:prod
  -n  Expression régulière sur le nom des moniteurs
  -N  Ne pas signaler les moniteurs sans données
  -C  Fichier d'identifiants (défaut /etc/centreon/datadog_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

while getopts "u:x:g:n:NC:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        g) marqueurs="$OPTARG" ;;
        n) nom="$OPTARG" ;;
        N) sans_donnees=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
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
for variable in DATADOG_CLE DATADOG_APPLICATION; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="Datadog"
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

entete_curl "DD-API-KEY: ${DATADOG_CLE}"
entete_curl "DD-APPLICATION-KEY: ${DATADOG_APPLICATION}"

page=0; total=0; muets=0
marqueurs_url=$(jq -rn --arg e "$marqueurs" '$e | @uri')
while :; do
    appel_json "/api/v1/monitor?page=${page}&page_size=200&monitor_tags=${marqueurs_url}" reponse
    lus=$(jq 'length' <<< "$reponse")
    while IFS="$SEP" read -r libelle statut sourdine; do
        [[ -z "$libelle" ]] && continue
        [[ -n "$nom" && ! "$libelle" =~ $nom ]] && continue
        total=$((total + 1))
        [[ "$sourdine" == "true" ]] && { muets=$((muets + 1)); continue; }
        case $statut in
            Alert) signaler $CRITICAL "$libelle" ;;
            Warn) signaler $WARNING "$libelle" ;;
            "No Data") (( sans_donnees == 0 )) && signaler $WARNING "${libelle} : sans données" ;;
        esac
    done < <(jq -r '.[] | [(.name | .[0:120]), .overall_state, ((.options.silenced // {}) | has("*"))] | map(tostring) | join("\u001f")' <<< "$reponse")
    wait $! || lecture_ratee
    (( lus < 200 )) && break
    page=$((page + 1))
done
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun moniteur ne correspond"; exit $UNKNOWN; }
mesure moniteurs "$total"
mesure anomalies "${#problemes[@]}" "" 1
mesure moniteurs_en_sourdine "$muets"
conclure "${total} moniteur(s) sans alerte$( (( muets > 0 )) && echo ", dont ${muets} en sourdine")"
