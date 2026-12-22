#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_gitlab.sh
# Description : Supervise un serveur GitLab par /-/readiness : base de données,
#               caches, Gitaly, files, sessions, et temps de réponse
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_gitlab.sh <ip> [-p <n>] [-H] [-k] [-w <n>] [-c <n>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# /-/readiness?all=1 interroge un à un les services dont GitLab dépend, sans
# authentification mais seulement depuis les adresses autorisées : ajouter le
# poller à gitlab_rails['monitoring_whitelist'] dans gitlab.rb. Sinon GitLab
# répond 404, et la sonde le signale en UNKNOWN.
#
# Contrôles :
#   - injoignable → CRITICAL
#   - composant en échec → CRITICAL, avec son nom et le message
#   - temps de réponse ≥ -w / -c ms (défaut 2000 / 8000)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_gitlab.sh 192.0.2.10
#
#   Serveur interne en HTTP :
#   ./check_gitlab.sh 192.0.2.10 -H -p 80
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_gitlab.sh $HOSTADDRESS$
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
temps_warning=2000
temps_critical=8000
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur GitLab (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -w  Temps de réponse avant WARNING, en ms (défaut 2000)
  -c  Temps de réponse avant CRITICAL, en ms (défaut 8000)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkw:c:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        w) temps_warning="$OPTARG" ;;
        c) temps_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port temps_warning temps_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="GitLab ${hote}"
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
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), authentification exigée"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, port, chemin ou version à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $CRITICAL ;;
    esac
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

debut=$(date +%s%N)
appel "/-/readiness?all=1" reponse "404 500 503"
temps=$(( ($(date +%s%N) - debut) / 1000000 ))
if [[ "$code_http" == "404" ]]; then
    echo "UNKNOWN - ${prefixe} : HTTP 404 sur /-/readiness, adresse du poller absente de monitoring_whitelist"
    exit $UNKNOWN
fi
if ! jq -e '.status or .master_check' <<< "$reponse" >/dev/null 2>&1; then
    # 502 et 503 de nginx (HTML) : GitLab démarre ou Puma est arrêté
    (( code_http >= 500 )) && { echo "CRITICAL - ${prefixe} : HTTP ${code_http}, l'application ne répond pas"; exit $CRITICAL; }
    echo "UNKNOWN - ${prefixe} : réponse illisible sur /-/readiness"
    exit $UNKNOWN
fi
total=$(jq '[to_entries[] | select(.value | type == "array")] | length' <<< "$reponse")
en_echec=0
while IFS="$SEP" read -r nom message; do
    [[ -z "$nom" ]] && continue
    en_echec=$((en_echec + 1))
    signaler $CRITICAL "${nom} en échec${message:+ : ${message}}"
done < <(jq -r 'to_entries[] | select(.value | type == "array") | .key as $n | .value[] | select(.status != "ok")
    | [($n | sub("_check$"; "")), (.message // "" | .[0:120] | gsub("\n"; " "))] | join("\u001f")' <<< "$reponse")
[[ "$(jq -r '.status' <<< "$reponse")" != "ok" && "$en_echec" == "0" ]] && signaler $CRITICAL "état global $(jq -r '.status' <<< "$reponse")"
comparer "$temps" "$temps_warning" "$temps_critical" "réponse en ${temps} ms"
mesure composants "$total"
mesure composants_en_echec "$en_echec" "" "" 1
mesure temps_reponse "$temps" ms "$temps_warning" "$temps_critical"
conclure "${total} composant(s) en bonne santé, réponse en ${temps} ms"
