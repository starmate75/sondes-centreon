#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_odoo.sh
# Description : Supervise un serveur Odoo : santé de l'application et de sa
#               base, temps de réponse, et gestionnaire de bases exposé
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_odoo.sh <site> [-p <n>] [-H] [-k] [-w <n>] [-c <n>]
#               [-g] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le gestionnaire de bases (/web/database/manager) permet de copier, d'effacer
# ou de restaurer toute l'entreprise derrière un seul mot de passe, vide à
# l'installation. Il est ouvert par défaut ; list_db = False le ferme.
#
# Contrôles :
#   - injoignable, ou base inaccessible → CRITICAL
#   - page de connexion en erreur → CRITICAL ; temps de réponse ≥ -w / -c ms
#     (défaut 2000 / 8000)
#   - gestionnaire de bases accessible → WARNING (sauf -g)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_odoo.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_odoo.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=443
https=1
insecure=0
temps_warning=2000
temps_critical=8000
gestionnaire=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <site> [options]

  <site>  Nom du serveur Odoo (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -w  Temps de réponse de la page de connexion avant WARNING, en ms (défaut
      2000)
  -c  Temps de réponse de la page de connexion avant CRITICAL, en ms (défaut
      8000)
  -g  Ne pas signaler le gestionnaire de bases accessible
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkw:c:gt:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        w) temps_warning="$OPTARG" ;;
        c) temps_critical="$OPTARG" ;;
        g) gestionnaire=1 ;;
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
prefixe="Odoo ${hote}"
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

# /web/health existe depuis Odoo 15 ; sans base choisie, il ne teste que le serveur
appel "/web/health?db_server_status=true" sante "404 500"
if [[ "$code_http" == "200" ]]; then
    [[ "$(jq -r '.status // empty' <<< "$sante" 2>/dev/null)" == "pass" ]] || signaler $CRITICAL "santé dégradée"
    [[ "$(jq -r 'if has("db_server_status") then .db_server_status else true end' <<< "$sante" 2>/dev/null)" == "true" ]] || signaler $CRITICAL "base de données inaccessible"
elif [[ "$code_http" == "500" ]]; then signaler $CRITICAL "contrôle de santé en erreur (HTTP 500), base inaccessible"; fi
# Sans base, la page de connexion renvoie ailleurs : inutile d'aller plus loin
(( etat != OK )) && conclure ""
debut=$(date +%s%N)
appel "/web/login" connexion "302 303 404 500"
temps=$(( ($(date +%s%N) - debut) / 1000000 ))
[[ "$code_http" == "500" ]] && signaler $CRITICAL "page de connexion en erreur (HTTP 500)"
[[ "$code_http" =~ ^(302|303|404)$ ]] && signaler $WARNING "page de connexion absente (aucune base pour ce nom de site)"
comparer "$temps" "$temps_warning" "$temps_critical" "page de connexion en ${temps} ms"
appel_json "/web/webclient/version_info" reponse "404" -H 'Content-Type: application/json' -d '{"jsonrpc":"2.0","method":"call","params":{}}'
version=$(jq -r '.result.server_version // "inconnue"' <<< "$reponse")
if (( gestionnaire == 0 )); then
    appel "/web/database/manager" page "303 403 404 500"
    # Fermé par list_db = False, il répond encore 200 avec un simple message
    [[ "$code_http" == "200" && "$page" == *"master_pwd"* ]] && signaler $WARNING "gestionnaire de bases accessible (list_db = False pour le fermer)"
fi
mesure temps_reponse "$temps" ms "$temps_warning" "$temps_critical"
conclure "version ${version}, base accessible, page de connexion en ${temps} ms"
