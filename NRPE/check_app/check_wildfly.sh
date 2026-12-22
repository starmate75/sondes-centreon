#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_wildfly.sh
# Description : Supervise un serveur WildFly ou JBoss EAP par son API de
#               gestion : état, rechargement en attente et déploiements en
#               échec
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_wildfly.sh <ip> [-p <n>] [-S] [-k] [-e <valeur>]
#               [-m <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un changement de configuration laisse souvent le serveur en « reload-required
# » : l'ancien réglage reste actif jusqu'au prochain redémarrage, qui
# l'appliquera par surprise. Un déploiement en échec, lui, n'empêche pas
# WildFly de démarrer.
#
# Contrôles :
#   - injoignable, ou serveur ni en marche ni en attente de rechargement →
#     CRITICAL
#   - rechargement ou redémarrage nécessaire → WARNING
#   - déploiement en échec → CRITICAL ; déploiement exigé (-e) absent ou
#     désactivé → CRITICAL
#   - mémoire Java ≥ -m % (défaut 90) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/wildfly_credentials.conf) :
# Compte de gestion créé par add-user.sh, rôle Monitor :
#   WILDFLY_USER="..."
#   WILDFLY_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_wildfly.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_wildfly.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=9990
https=0
insecure=0
exiges=""
memoire_warning=90
fichier_creds="/etc/centreon/wildfly_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur WildFly (premier argument)
  -p  Port (défaut 9990)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -e  Déploiements exigés, séparés par des virgules (exemple : boutique.war)
  -m  Mémoire Java avant WARNING, en % du maximum (défaut 90)
  -C  Fichier d'identifiants (défaut /etc/centreon/wildfly_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Ske:m:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        e) exiges="$OPTARG" ;;
        m) memoire_warning="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port memoire_warning delai; do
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
for variable in WILDFLY_USER WILDFLY_PASS; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="WildFly ${hote}"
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

compte_curl "$WILDFLY_USER" "$WILDFLY_PASS"
options_curl+=(--digest -H 'Content-Type: application/json')

# Lance une opération de gestion et range son résultat dans la variable nommée $2
gerer() {
    appel_json "/management" retour_gestion "500" -d "$1"
    # shellcheck disable=SC2154
    printf -v "$2" '%s' "$(jq -c 'if .outcome == "success" then .result else {echec: (."failure-description" // "refusé" | tostring)} end' <<< "$retour_gestion")"
}
gerer '{"operation":"read-resource","include-runtime":true,"recursive":false}' serveur
statut=$(jq -r '."server-state" // empty' <<< "$serveur")
[[ -z "$statut" ]] && { echo "UNKNOWN - ${prefixe} : état du serveur illisible ($(jq -r '.echec // "domaine géré : interroger un serveur autonome"' <<< "$serveur" | cut -c1-140))"; exit $UNKNOWN; }
version=$(jq -r '(."product-name" // "WildFly") + " " + (."product-version" // ."release-version" // "?")' <<< "$serveur")
case $statut in
    running) ;;
    reload-required) signaler $WARNING "rechargement nécessaire, configuration modifiée pas appliquée" ;;
    restart-required) signaler $WARNING "redémarrage nécessaire, configuration modifiée pas appliquée" ;;
    *) signaler $CRITICAL "serveur ${statut}" ;;
esac
gerer '{"operation":"read-resource","include-runtime":true,"address":[{"deployment":"*"}]}' deploiements
total=0; en_echec=0; presents=" "
while IFS="$SEP" read -r nom actif resultat; do
    [[ -z "$nom" ]] && continue
    [[ "$actif" == "true" ]] || continue
    total=$((total + 1)); presents+="${nom} "
    [[ "$resultat" == "FAILED" ]] && { en_echec=$((en_echec + 1)); signaler $CRITICAL "déploiement ${nom} en échec"; }
done < <(jq -r 'if type == "array" then .[].result | [.name, .enabled, .status // ""] | map(tostring) | join("\u001f") else empty end' <<< "$deploiements")
IFS=',' read -r -a liste <<< "$exiges"
for nom in "${liste[@]}"; do
    [[ "$presents" == *" ${nom} "* ]] || signaler $CRITICAL "déploiement ${nom} absent ou désactivé"
done
gerer '{"operation":"read-attribute","name":"heap-memory-usage","address":[{"core-service":"platform-mbean"},{"type":"memory"}]}' memoire
taux=$(jq -r 'if (.max // 0) > 0 then (.used * 100 / .max | floor) else 0 end' <<< "$memoire")
comparer "$taux" "$memoire_warning" "" "mémoire Java à ${taux} %"
mesure deploiements "$total"
mesure deploiements_en_echec "$en_echec" "" "" 1
mesure memoire "$taux" % "$memoire_warning"
conclure "${version}, ${total} déploiement(s) en marche, mémoire Java à ${taux} %"
