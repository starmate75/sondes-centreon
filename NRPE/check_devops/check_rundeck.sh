#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rundeck.sh
# Description : Supervise un serveur Rundeck : disponibilité, mode d'exécution
#               (actif ou passif), file du planificateur et mémoire Java
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_rundeck.sh <ip> [-p <n>] [-S] [-k] [-w <n>] [-c <n>]
#               [-b <valeur>] [-v <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# En mode passif, utilisé pour une maintenance ou sur le serveur de secours,
# Rundeck n'exécute plus rien : ni les lancements manuels, ni les travaux
# planifiés. L'interface reste entièrement utilisable, et le mode survit à
# l'oubli.
#
# Contrôles :
#   - injoignable → CRITICAL
#   - mode d'exécution passif → CRITICAL
#   - toutes les places du planificateur occupées → WARNING
#   - mémoire Java ≥ -w / -c % (défaut 85 / 95)
#
# Fichier d'identifiants (-C, défaut /etc/centreon/rundeck_credentials.conf) :
# Jeton d'API, droit system:read :
#   RUNDECK_TOKEN="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_rundeck.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_rundeck.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=4440
https=0
insecure=0
memoire_warning=85
memoire_critical=95
chemin=""
version_api=41
fichier_creds="/etc/centreon/rundeck_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Rundeck (premier argument)
  -p  Port (défaut 4440)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Occupation de la mémoire Java avant WARNING, en % du maximum (défaut 85)
  -c  Occupation de la mémoire Java avant CRITICAL, en % du maximum (défaut 95)
  -b  Préfixe d'URL de Rundeck, par exemple /rundeck (vide par défaut)
  -v  Version de l'API à utiliser (défaut 41, soit Rundeck 4 et plus)
  -C  Fichier d'identifiants (défaut /etc/centreon/rundeck_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:b:v:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) memoire_warning="$OPTARG" ;;
        c) memoire_critical="$OPTARG" ;;
        b) chemin="$OPTARG" ;;
        v) version_api="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port memoire_warning memoire_critical version_api delai; do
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
[[ -n "${RUNDECK_TOKEN:-}" ]] || { echo "UNKNOWN - RUNDECK_TOKEN absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Rundeck ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
perfdata=""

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

entete_curl "X-Rundeck-Auth-Token: ${RUNDECK_TOKEN}"
options_curl+=(-H 'Accept: application/json')

base_url+="${chemin%/}"
appel_json "/api/${version_api%.*}/system/info" reponse
IFS="$SEP" read -r version mode en_cours places libre alloue maximum < <(jq -r '.system | [.rundeck.version // "?", .executions.executionMode // "?", .stats.scheduler.running // 0, .stats.scheduler.threadPoolSize // 0, .stats.memory.free // 0, .stats.memory.total // 0, .stats.memory.max // 0] | map(tostring) | join("\u001f")' <<< "$reponse")
[[ "$mode" == "?" ]] && { echo "UNKNOWN - ${prefixe} : mode d'exécution absent de la réponse"; exit $UNKNOWN; }
[[ "$mode" != "active" ]] && signaler $CRITICAL "mode ${mode}, aucun travail ne s'exécute"
(( places > 0 && en_cours >= places )) && signaler $WARNING "${en_cours} travaux en cours, toutes les places du planificateur sont prises"
taux=0
(( maximum > 0 )) && taux=$(( (alloue - libre) * 100 / maximum ))
comparer "$taux" "$memoire_warning" "$memoire_critical" "mémoire Java à ${taux} %"
mesure travaux_en_cours "$en_cours" "" "$places"
mesure memoire "$taux" % "$memoire_warning" "$memoire_critical"
conclure "version ${version%%-*}, mode actif, ${en_cours}/${places} travail(aux) en cours, mémoire Java à ${taux} %"
