#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_matrix.sh
# Description : Supervise un serveur de messagerie Matrix (Synapse, Dendrite,
#               Conduit) : API cliente, fédération et découverte par le nom de
#               domaine
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_matrix.sh <site> [-p <n>] [-H] [-k] [-d <valeur>] [-F]
#               [-w <n>] [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un serveur Matrix peut très bien servir ses propres utilisateurs et être
# coupé de tous les autres : fichier .well-known disparu après une refonte du
# site principal, ou clé de signature périmée. Les messages venus d'ailleurs
# n'arrivent plus, sans erreur visible.
#
# Contrôles :
#   - API cliente injoignable ou illisible → CRITICAL
#   - clé de signature absente ou périmée, ou nom de serveur différent de -d →
#     CRITICAL
#   - découverte par https://<domaine>/.well-known/matrix/server (avec -d)
#     absente → WARNING
#   - temps de réponse ≥ -w / -c ms (défaut 1000 / 5000)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_matrix.sh 192.0.2.10
#
#   Serveur derrière un nom de domaine délégué :
#   ./check_matrix.sh matrix.exemple.fr -d exemple.fr
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_matrix.sh $HOSTADDRESS$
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
domaine=""
sans_federation=0
temps_warning=1000
temps_critical=5000
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <site> [options]

  <site>  Nom du serveur Matrix (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -d  Nom de domaine Matrix (la partie après les deux-points), pour vérifier la
      découverte
  -F  Ne pas contrôler la fédération (serveur fermé)
  -w  Temps de réponse avant WARNING, en ms (défaut 1000)
  -c  Temps de réponse avant CRITICAL, en ms (défaut 5000)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkd:Fw:c:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        d) domaine="$OPTARG" ;;
        F) sans_federation=1 ;;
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
prefixe="Matrix ${hote}"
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

debut=$(date +%s%N)
appel_json "/_matrix/client/versions" versions
temps=$(( ($(date +%s%N) - debut) / 1000000 ))
derniere=$(jq -r '.versions // [] | last // empty' <<< "$versions")
[[ -z "$derniere" ]] && { echo "UNKNOWN - ${prefixe} : la réponse n'est pas celle d'un serveur Matrix"; exit $UNKNOWN; }
comparer "$temps" "$temps_warning" "$temps_critical" "réponse en ${temps} ms"
mesure temps_reponse "$temps" ms "$temps_warning" "$temps_critical"
logiciel="serveur"
texte=", fédération non contrôlée"
if (( sans_federation == 0 )); then
    appel "/_matrix/federation/v1/version" reponse "404"
    [[ "$code_http" == "200" ]] && logiciel=$(jq -r '"\(.server.name) \(.server.version)"' <<< "$reponse" 2>/dev/null)
    appel "/_matrix/key/v2/server" cles "404"
    if [[ "$code_http" == "404" ]]; then signaler $CRITICAL "clé de signature introuvable, fédération fermée ou servie par une autre adresse"
    else
        IFS="$SEP" read -r nom_serveur validite nb_cles < <(jq -r '[.server_name // "", (.valid_until_ts // 0 | . / 1000 | floor), (.verify_keys // {} | length)] | map(tostring) | join("\u001f")' <<< "$cles")
        (( nb_cles == 0 )) && signaler $CRITICAL "aucune clé de signature"
        (( validite < $(date +%s) )) && signaler $CRITICAL "clé de signature périmée"
        [[ -n "$domaine" && "$nom_serveur" != "$domaine" ]] && signaler $CRITICAL "serveur nommé ${nom_serveur}, ${domaine} attendu"
        texte=", fédération ouverte pour ${nom_serveur}"
    fi
    if [[ -n "$domaine" ]]; then
        delegation=$(curl -s -L --max-time "$delai" "https://${domaine}/.well-known/matrix/server" 2>/dev/null | jq -r '."m.server" // empty' 2>/dev/null)
        if [[ -n "$delegation" ]]; then texte+=", déléguée à ${delegation}"
        # Sans délégation, les autres serveurs essaient le port 8448 du domaine
        elif ! timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/8448"' "$domaine" 2>/dev/null; then
            signaler $WARNING "découverte impossible : ni .well-known/matrix/server, ni port 8448 sur ${domaine}"
        fi
    fi
fi
conclure "${logiciel} (API ${derniere})${texte}, réponse en ${temps} ms"
