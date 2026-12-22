#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rabbitmq_liens.sh
# Description : Contrôle les liens entre serveurs RabbitMQ : transferts
#               (shovel) et fédérations interrompus, avec l'erreur rapportée
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_rabbitmq_liens.sh <ip> [-p <n>] [-S] [-k] [-n <n>]
#               [-x <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un transfert ou une fédération coupés laissent les deux serveurs en parfaite
# santé : seuls les messages ne passent plus de l'un à l'autre. Les greffons
# rabbitmq_shovel_management et rabbitmq_federation_management doivent être
# activés pour que l'API les décrive.
#
# Contrôles :
#   - lien ni en marche, ni en cours de démarrage → CRITICAL, avec l'erreur
#   - lien en cours de démarrage ou de reconnexion → WARNING
#   - moins de -n liens en marche → CRITICAL
#   - aucun des deux greffons actif → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/rabbitmq_credentials.conf) :
# Compte avec l'étiquette monitoring :
#   RABBITMQ_USER="..."
#   RABBITMQ_PASSWORD="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_rabbitmq_liens.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_rabbitmq_liens.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=15672
https=0
insecure=0
minimum=0
exclusion=""
fichier_creds="/etc/centreon/rabbitmq_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur RabbitMQ (premier argument)
  -p  Port (défaut 15672)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -n  Nombre minimal de liens en marche (défaut 0)
  -x  Expression régulière des liens à ignorer, sur leur nom
  -C  Fichier d'identifiants (défaut /etc/centreon/rabbitmq_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skn:x:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        n) minimum="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port minimum delai; do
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
for variable in RABBITMQ_USER RABBITMQ_PASSWORD; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="RabbitMQ liens ${hote}"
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

compte_curl "$RABBITMQ_USER" "$RABBITMQ_PASSWORD"

appel "/api/shovels" transferts "404"
code_transferts=$code_http
appel "/api/federation-links" federations "404"
if [[ "$code_transferts" == "404" && "$code_http" == "404" ]]; then
    echo "UNKNOWN - ${prefixe} : ni rabbitmq_shovel_management ni rabbitmq_federation_management n'est activé"
    exit $UNKNOWN
fi
[[ "$code_transferts" == "404" ]] && transferts="[]"
[[ "$code_http" == "404" ]] && federations="[]"
total=0; en_marche=0
while IFS="$SEP" read -r genre nom statut raison; do
    [[ -z "$genre" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    case $statut in
        running) en_marche=$((en_marche + 1)) ;;
        starting) signaler $WARNING "${genre} ${nom} en cours de connexion" ;;
        *) signaler $CRITICAL "${genre} ${nom} interrompu (${statut})${raison:+ : ${raison}}" ;;
    esac
done < <(jq -r -s '(.[0][] | ["transfert", (.vhost // "") + "/" + .name, .state, (.reason // "" | tostring | .[0:140])]),
    (.[1][] | ["fédération", (.vhost // "") + "/" + (.upstream // "?") + "/" + (.exchange // .queue // "?"), .status, (.error // "" | tostring | .[0:140])])
    | map(. // "" | tostring | gsub("\n"; " ")) | join("\u001f")' <<< "${transferts}${federations}")
(( en_marche < ${minimum%.*} )) && signaler $CRITICAL "${en_marche} lien(s) en marche, ${minimum} attendu(s) au moins"
mesure liens "$total"
mesure liens_en_marche "$en_marche"
(( total == 0 && etat == OK )) && conclure "aucun transfert ni fédération configuré"
conclure "${en_marche} lien(s) en marche"
