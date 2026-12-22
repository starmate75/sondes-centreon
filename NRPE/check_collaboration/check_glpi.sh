#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_glpi.sh
# Description : Supervise un serveur GLPI par sa page d'état : base, annuaires,
#               collecteurs de courriels et actions automatiques bloquées
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_glpi.sh <site> [-p <n>] [-H] [-k] [-b <valeur>]
#               [-x <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand le collecteur de courriels de GLPI s'arrête, les demandes envoyées par
# message n'ouvrent plus de ticket : le support croit la journée calme. Une
# action automatique plantée reste « en cours » pour toujours et n'est plus
# jamais relancée.
#
# Contrôles :
#   - injoignable, ou composant en erreur (base, fichiers, annuaire,
#     collecteur…) → CRITICAL
#   - composant en avertissement → WARNING
#   - action automatique bloquée ou en erreur → WARNING, avec son nom
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_glpi.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_glpi.sh $HOSTADDRESS$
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
chemin=""
exclusion=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <site> [options]

  <site>  Nom du serveur GLPI (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -b  Sous-répertoire d'installation (exemple : /glpi)
  -x  Expression régulière des composants à ignorer (exemple : ldap)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkb:x:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        b) chemin="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="GLPI ${hote}"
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

chemin="${chemin%/}"
appel_json "${chemin}/status.php?format=json" reponse "500 503"
jq -e '.glpi.status' <<< "$reponse" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : status.php ne décrit pas un GLPI (version 10 ou supérieure attendue)"; exit $UNKNOWN; }
total=0; bloquees=0; en_erreur=0
while IFS="$SEP" read -r nom statut detail; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    [[ "$statut" == "NO_DATA" ]] && continue
    total=$((total + 1))
    case $statut in
        OK) ;;
        WARNING) signaler $WARNING "${nom} en avertissement${detail:+ : ${detail}}" ;;
        *) if [[ "$nom" == "crontasks" ]]; then signaler $WARNING "actions automatiques : ${detail:-${statut}}"; else signaler $CRITICAL "${nom} en erreur${detail:+ : ${detail}}"; fi ;;
    esac
done < <(jq -r 'to_entries[] | select(.value | type == "object") | .key as $k
    | [$k, (.value.status // "NO_DATA"), (if $k == "crontasks" then "" else ([.value.status_msg // empty, (.value.servers // [] | if type == "object" then to_entries[] | select(.value.status? != "OK") | "\(.key) \(.value.status? // "")" else empty end)] | join(", ") | .[0:140]) end)] | map(tostring) | join("\u001f")' <<< "$reponse")
IFS="$SEP" read -r bloquees en_erreur fautives < <(jq -r '.crontasks | (.stuck // []) as $b | (.errored // []) as $e
    | [($b | length), ($e | length), ([$b[], $e[]] | map(if type == "object" then .name // tostring else tostring end) | unique | .[:4] | join(", "))] | map(tostring) | join("\u001f")' <<< "$reponse")
if [[ -z "$exclusion" || ! "crontasks" =~ $exclusion ]]; then
    (( bloquees + en_erreur > 0 )) && signaler $WARNING "${bloquees} action(s) automatique(s) bloquée(s) et ${en_erreur} en erreur : ${fautives}"
fi
mesure composants "$total"
mesure actions_bloquees "$bloquees" "" 1
mesure actions_en_erreur "$en_erreur" "" 1
conclure "${total} composant(s) contrôlé(s) en ordre, aucune action automatique bloquée"
