#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_zookeeper_ensemble.sh
# Description : Contrôle un ensemble ZooKeeper par son serveur d'administration
#               : suiveurs synchronisés, requêtes en attente, descripteurs et
#               taille des données
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_zookeeper_ensemble.sh <ip> [-p <n>] [-S] [-k] [-n <n>]
#               [-w <n>] [-c <n>] [-d <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# check_zookeeper.sh interroge un nœud par les commandes à quatre lettres,
# souvent fermées. Celle-ci passe par le serveur d'administration HTTP, actif
# par défaut depuis la version 3.5, et juge l'ensemble : seul le meneur sait
# combien de suiveurs le suivent vraiment. À lancer sur chaque nœud ; les
# suiveurs ne contrôlent que leur propre état.
#
# Contrôles :
#   - injoignable, ou nœud hors de l'ensemble (pas en service) → CRITICAL
#   - moins de -n suiveurs synchronisés, vu du meneur (facultatif) → CRITICAL
#   - requêtes en attente ≥ -w / -c (défaut 10 / 100)
#   - descripteurs ≥ -d % (défaut 85) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_zookeeper_ensemble.sh 192.0.2.10
#
#   Ensemble de trois nœuds :
#   ./check_zookeeper_ensemble.sh 192.0.2.10 -n 2
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_zookeeper_ensemble.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8080
https=0
insecure=0
suiveurs=0
attente_warning=10
attente_critical=100
descripteurs=85
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du nœud ZooKeeper (premier argument)
  -p  Port (défaut 8080)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -n  Nombre de suiveurs synchronisés attendu sur le meneur (défaut 0 : pas de
      contrôle)
  -w  Requêtes en attente avant WARNING (défaut 10)
  -c  Requêtes en attente avant CRITICAL (défaut 100)
  -d  Occupation des descripteurs avant WARNING, en % (défaut 85)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skn:w:c:d:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        n) suiveurs="$OPTARG" ;;
        w) attente_warning="$OPTARG" ;;
        c) attente_critical="$OPTARG" ;;
        d) descripteurs="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port suiveurs attente_warning attente_critical descripteurs delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="ZooKeeper ensemble ${hote}"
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

appel_json "/commands/monitor" reponse
IFS="$SEP" read -r erreur version role synchronises attente ouverts maximum noeuds donnees latence < <(jq -r '[.error // "", .version // "?", .server_state // "", .synced_followers // "", .outstanding_requests // 0, .open_file_descriptor_count // 0, .max_file_descriptor_count // 0, .znode_count // 0, .approximate_data_size // 0, .avg_latency // 0] | map(tostring) | join("\u001f")' <<< "$reponse")
if [[ -n "$erreur" || -z "$role" ]]; then
    echo "CRITICAL - ${prefixe} : nœud hors service (${erreur:-aucun rôle})"
    exit $CRITICAL
fi
texte="$role"
if [[ "$role" == "leader" ]]; then
    synchronises=${synchronises%.*}
    (( ${synchronises:-0} < ${suiveurs%.*} )) && signaler $CRITICAL "${synchronises:-0} suiveur(s) synchronisé(s), ${suiveurs} attendu(s)"
    mesure suiveurs_synchronises "${synchronises:-0}"
    texte="leader avec ${synchronises:-0} suiveur(s) synchronisé(s)"
elif [[ "$role" == "standalone" ]] && (( ${suiveurs%.*} > 0 )); then
    signaler $CRITICAL "nœud seul (standalone), ensemble attendu"
fi
comparer "$attente" "$attente_warning" "$attente_critical" "${attente} requête(s) en attente"
taux=0
(( maximum > 0 )) && taux=$((ouverts * 100 / maximum))
comparer "$taux" "$descripteurs" "" "descripteurs occupés à ${taux} %"
mesure requetes_en_attente "$attente" "" "$attente_warning" "$attente_critical"
mesure descripteurs "$taux" % "$descripteurs"
mesure noeuds_de_donnees "$noeuds"
mesure taille_donnees "$donnees" B
mesure latence_moyenne "$latence" ms
conclure "${texte}, ${noeuds} nœud(s) de données, ${attente} requête(s) en attente"
