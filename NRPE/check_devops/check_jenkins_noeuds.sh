#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_jenkins_noeuds.sh
# Description : Contrôle les nœuds d'exécution (agents) d'un serveur Jenkins :
#               hors ligne, et espace disque de leur répertoire de travail
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_jenkins_noeuds.sh <ip> [-p <n>] [-S] [-k] [-w <n>]
#               [-c <n>] [-x <valeur>] [-b <valeur>] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un agent perdu ne fait échouer aucun travail : ceux qui portent son étiquette
# attendent. Jenkins met aussi hors ligne de lui-même un agent dont le disque
# est presque plein, bien après le moment où il aurait fallu faire le ménage.
#
# Contrôles :
#   - nœud hors ligne → CRITICAL, avec le motif ; nœud retiré à la main →
#     compté à part, sans alerte
#   - espace libre du répertoire de travail ≤ -w / -c Go (défaut 10 / 2)
#
# Fichier d'identifiants (-C, défaut /etc/centreon/jenkins_credentials.conf ;
# facultatif) :
# Jeton d'API d'un compte avec Overall/Read :
#   JENKINS_USER="..."
#   JENKINS_TOKEN="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_jenkins_noeuds.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_jenkins_noeuds.sh $HOSTADDRESS$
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
disque_warning=10
disque_critical=2
exclusion=""
chemin=""
fichier_creds="/etc/centreon/jenkins_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Jenkins nœuds (premier argument)
  -p  Port (défaut 8080)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Espace libre du répertoire de travail avant WARNING, en Go (défaut 10)
  -c  Espace libre du répertoire de travail avant CRITICAL, en Go (défaut 2)
  -x  Expression régulière des nœuds à ignorer, sur leur nom
  -b  Préfixe d'URL de Jenkins, par exemple /jenkins (vide par défaut)
  -C  Fichier d'identifiants (défaut /etc/centreon/jenkins_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:x:b:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) disque_warning="$OPTARG" ;;
        c) disque_critical="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        b) chemin="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port disque_warning disque_critical delai; do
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

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Jenkins nœuds ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
perfdata=""

# Ajoute un compte et son mot de passe à la configuration curl : le secret
# n'apparaît jamais dans la liste des processus
compte_curl() {
    local texte="$1:$2"
    texte=${texte//\\/\\\\}
    printf 'user = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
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

[[ -n "${JENKINS_USER:-}" ]] && compte_curl "$JENKINS_USER" "${JENKINS_TOKEN:-}"

base_url+="${chemin%/}"
appel_json "/computer/api/json?tree=computer%5BdisplayName,offline,temporarilyOffline,offlineCauseReason,numExecutors,monitorData%5B*%5D%5D" reponse
total=0; hors_ligne=0; retires=0; plus_petit=""
while IFS="$SEP" read -r nom absent retire motif libre; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    if [[ "$retire" == "true" ]]; then retires=$((retires + 1)); continue; fi
    if [[ "$absent" == "true" ]]; then
        hors_ligne=$((hors_ligne + 1))
        signaler $CRITICAL "nœud ${nom} hors ligne${motif:+ : ${motif}}"
        continue
    fi
    [[ -z "$libre" ]] && continue
    giga=$(LC_ALL=C awk -v o="$libre" 'BEGIN { printf "%.1f", o / 1073741824 }')
    plus_petit=$(LC_ALL=C awk -v a="${plus_petit:-$giga}" -v b="$giga" 'BEGIN { print (a < b) ? a : b }')
    case $(LC_ALL=C awk -v v="$giga" -v w="$disque_warning" -v c="$disque_critical" 'BEGIN { print (c != "" && v <= c) ? 2 : (w != "" && v <= w) ? 1 : 0 }') in
        2) signaler $CRITICAL "nœud ${nom} : ${giga} Go libres" ;;
        1) signaler $WARNING "nœud ${nom} : ${giga} Go libres" ;;
    esac
done < <(jq -r '.computer[] | [.displayName, .offline, .temporarilyOffline, (.offlineCauseReason // "" | .[0:120] | gsub("\n"; " ")),
    (.monitorData["hudson.node_monitors.DiskSpaceMonitor"].size // "")] | map(tostring) | join("\u001f")' <<< "$reponse")
mesure noeuds "$total"
mesure noeuds_hors_ligne "$hors_ligne" "" "" 1
[[ -n "$plus_petit" ]] && mesure espace_libre_minimal "$plus_petit" GB
conclure "$((total - retires)) nœud(s) en ligne, ${retires} retiré(s) à la main${plus_petit:+, au moins ${plus_petit} Go libres}"
