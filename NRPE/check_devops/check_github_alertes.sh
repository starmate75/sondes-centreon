#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_github_alertes.sh
# Description : Compte les alertes de sécurité ouvertes d'un dépôt GitHub :
#               dépendances vulnérables (Dependabot), failles du code et
#               secrets publiés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_github_alertes.sh <depot> [-u <valeur>] [-x <valeur>]
#               [-g <valeur>] [-S <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# GitHub n'écrit qu'aux personnes qui suivent le dépôt, et ces courriels
# finissent dans un dossier. Un secret publié est exploité dans les minutes qui
# suivent.
#
# Contrôles :
#   - secret publié → CRITICAL ; faille critique → CRITICAL
#   - faille de gravité supérieure ou égale à -g (défaut high) → WARNING
#   - source désactivée sur le dépôt → UNKNOWN : elle ne protège rien
#
# Fichier d'identifiants (-C, défaut /etc/centreon/github_credentials.conf) :
# Jeton limité au dépôt, en lecture sur Dependabot alerts, Code scanning alerts
# et Secret scanning alerts :
#   GITHUB_JETON="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_github_alertes.sh exemple/projet
#
#   Avec l'analyse de code :
#   ./check_github_alertes.sh exemple/projet -S dependabot,code-scanning,secret-scanning -g medium
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_github_alertes.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://api.github.com"
relais=""
gravite="high"
sources="dependabot,secret-scanning"
fichier_creds="/etc/centreon/github_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <depot> [options]

  <depot>  Dépôt GitHub, sous la forme propriétaire/nom (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut https://api.github.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -g  Gravité minimale signalée : low, medium, high ou critical (défaut high)
  -S  Alertes lues : dependabot, code-scanning, secret-scanning (défaut
      dependabot,secret-scanning)
  -C  Fichier d'identifiants (défaut /etc/centreon/github_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:g:S:C:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        g) gravite="$OPTARG" ;;
        S) sources="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Dépôt GitHub : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<depot> doit être le premier argument)"; exit $UNKNOWN; }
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
[[ -n "${GITHUB_JETON:-}" ]] || { echo "UNKNOWN - GITHUB_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

base_url="${url%/}"
prefixe="Alertes GitHub ${hote}"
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

entete_curl "Authorization: Bearer ${GITHUB_JETON}"

[[ "$hote" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { echo "UNKNOWN - Dépôt invalide : ${hote} (propriétaire/nom)"; exit $UNKNOWN; }
case $gravite in low|medium|high|critical) ;; *) echo "UNKNOWN - Gravité inconnue : ${gravite}"; exit $UNKNOWN ;; esac
IFS=',' read -r -a liste <<< "$sources"
total=0
for source_alertes in "${liste[@]}"; do
    case $source_alertes in dependabot|code-scanning|secret-scanning) ;; *) echo "UNKNOWN - Source inconnue : ${source_alertes}"; exit $UNKNOWN ;; esac
    appel_json "/repos/${hote}/${source_alertes}/alerts?state=open&per_page=100" reponse "403 404"
    if [[ "$code_http" != "200" ]]; then signaler $UNKNOWN "${source_alertes} illisible ($(jq -r '.message // "sans motif"' <<< "$reponse" | cut -c1-100))"; continue; fi
    jq -e 'type == "array"' <<< "$reponse" >/dev/null || lecture_ratee
    IFS="$SEP" read -r nombre critiques retenues exemples < <(jq -r --arg source "$source_alertes" --arg mini "$gravite" '
        def rang: {"low": 1, "note": 1, "medium": 2, "moderate": 2, "warning": 2, "high": 3, "error": 3, "critical": 4}[. // "low"] // 1;
        [.[] | {g: (if $source == "secret-scanning" then 4 elif $source == "dependabot" then (.security_advisory.severity | rang) else ((.rule.security_severity_level // .rule.severity) | rang) end),
                n: (if $source == "dependabot" then (.dependency.package.name + " (" + (.security_advisory.cve_id // .security_advisory.ghsa_id // "?") + ")") elif $source == "secret-scanning" then (.secret_type_display_name // .secret_type) else (.rule.description // .rule.id) end)}]
        | [length, (map(select(.g == 4)) | length), (map(select(.g >= ($mini | rang))) | length), (map(select(.g >= ($mini | rang))) | sort_by(-.g) | map(.n) | unique | .[0:3] | join(", "))] | map(tostring) | join("\u001f")' <<< "$reponse")
    wait $! || lecture_ratee
    total=$((total + nombre))
    case $source_alertes in
        dependabot) libelle="dépendance(s) vulnérable(s)" ;;
        code-scanning) libelle="faille(s) dans le code" ;;
        *) libelle="secret(s) publié(s)" ;;
    esac
    if (( critiques > 0 )); then signaler $CRITICAL "${retenues} ${libelle}, dont ${critiques} critique(s) : ${exemples}"
    elif (( retenues > 0 )); then signaler $WARNING "${retenues} ${libelle} : ${exemples}"; fi
    mesure "alertes_${source_alertes//-/_}" "$nombre"
done
conclure "aucune alerte de gravité ${gravite} ou plus (${total} ouverte(s) en dessous)"
