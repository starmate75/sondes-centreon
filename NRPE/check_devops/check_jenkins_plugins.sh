#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_jenkins_plugins.sh
# Description : Contrôle les greffons d'un serveur Jenkins : greffons
#               indispensables absents, redémarrage nécessaire, et mises à jour
#               en attente
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_jenkins_plugins.sh <ip> [-p <n>] [-S] [-k] [-w <n>]
#               [-c <n>] [-g <valeur>] [-b <valeur>] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Après une mise à jour, un greffon dont une dépendance manque n'est tout
# simplement pas chargé : Jenkins démarre, l'API ne le liste plus, et les
# travaux qui s'en servent échouent avec une erreur obscure. D'où l'option -g.
# Les greffons sont aussi la première source de failles de Jenkins, d'où le
# suivi des mises à jour.
#
# Contrôles :
#   - greffon indispensable (-g) absent, pas chargé ou désactivé → CRITICAL
#   - greffon activé ou désactivé en attente d'un redémarrage → WARNING
#   - mises à jour en attente ≥ -w / -c (défaut 10 / aucun)
#   - greffons désactivés comptés à part, sans alerte
#
# Fichier d'identifiants (-C, défaut /etc/centreon/jenkins_credentials.conf ;
# facultatif) :
# Jeton d'API d'un compte avec Overall/SystemRead ou Administer :
#   JENKINS_USER="..."
#   JENKINS_TOKEN="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_jenkins_plugins.sh 192.0.2.10
#
#   Exiger Git et les pipelines :
#   ./check_jenkins_plugins.sh 192.0.2.10 -g git,workflow-aggregator
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_jenkins_plugins.sh $HOSTADDRESS$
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
maj_warning=10
maj_critical=""
attendus=""
chemin=""
fichier_creds="/etc/centreon/jenkins_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Jenkins greffons (premier argument)
  -p  Port (défaut 8080)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Mises à jour en attente avant WARNING (défaut 10)
  -c  Mises à jour en attente avant CRITICAL (aucun seuil par défaut)
  -g  Greffons indispensables (noms courts), séparés par des virgules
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

while getopts "p:Skw:c:g:b:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) maj_warning="$OPTARG" ;;
        c) maj_critical="$OPTARG" ;;
        g) attendus="$OPTARG" ;;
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
for nombre in port maj_warning maj_critical delai; do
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
prefixe="Jenkins greffons ${hote}"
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

[[ -n "${JENKINS_USER:-}" ]] && compte_curl "$JENKINS_USER" "${JENKINS_TOKEN:-}"

base_url+="${chemin%/}"
appel_json "/pluginManager/api/json?tree=plugins%5BshortName,version,active,enabled,hasUpdate%5D" reponse
jq -e '.plugins | type == "array"' <<< "$reponse" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : liste des greffons refusée à ce compte"; exit $UNKNOWN; }
IFS="$SEP" read -r total desactives maj liste < <(jq -r '[(.plugins | length), ([.plugins[] | select(.enabled == false)] | length),
    ([.plugins[] | select(.hasUpdate == true)] | length), ([.plugins[] | select(.hasUpdate == true) | .shortName][:8] | join(", "))] | map(tostring) | join("\u001f")' <<< "$reponse")
while IFS="$SEP" read -r nom version; do
    [[ -n "$nom" ]] && signaler $WARNING "greffon ${nom} ${version} : redémarrage nécessaire"
done < <(jq -r '.plugins[] | select(.enabled != .active) | [.shortName, .version] | join("\u001f")' <<< "$reponse")
IFS=',' read -r -a liste_attendus <<< "$attendus"
for nom in "${liste_attendus[@]}"; do
    jq -e --arg n "$nom" 'any(.plugins[]; .shortName == $n and .active)' <<< "$reponse" >/dev/null || signaler $CRITICAL "greffon ${nom} absent ou pas chargé"
done
comparer "$maj" "$maj_warning" "$maj_critical" "${maj} mise(s) à jour en attente (${liste})"
mesure greffons "$total"
mesure mises_a_jour "$maj" "" "$maj_warning" "$maj_critical"
mesure greffons_desactives "$desactives"
conclure "${total} greffon(s) chargé(s), ${maj} mise(s) à jour en attente, ${desactives} désactivé(s)"
