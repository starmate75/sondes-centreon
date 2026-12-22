#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nextcloud.sh
# Description : Supervise un serveur Nextcloud : maintenance oubliée, mises à
#               jour en attente, espace libre, cache PHP et utilisateurs actifs
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_nextcloud.sh <site> [-p <n>] [-H] [-k] [-b <valeur>]
#               [-w <n>] [-c <n>] [-a] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une mise à jour interrompue laisse Nextcloud en mode maintenance : la page
# répond, les clients de synchronisation attendent en silence. Sans jeton, la
# sonde se limite à cet état public ; avec lui, elle lit l'espace, les versions
# et le cache.
#
# Contrôles :
#   - injoignable, ou mode maintenance → CRITICAL
#   - base à mettre à niveau après une mise à jour → CRITICAL
#   - espace libre ≤ -w / -c Go (défaut 20 / 5)
#   - nouvelle version de Nextcloud disponible → WARNING ; applications à
#     mettre à jour, avec -a → WARNING
#   - cache OPcache plein → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/nextcloud_credentials.conf ;
# facultatif) :
# Créé par : occ config:app:set serverinfo token --value <jeton> :
#   NEXTCLOUD_JETON="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_nextcloud.sh 192.0.2.10
#
#   Installation dans un sous-répertoire :
#   ./check_nextcloud.sh www.exemple.fr -b /nextcloud -C /etc/centreon/nextcloud.conf
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_nextcloud.sh $HOSTADDRESS$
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
libre_warning=20
libre_critical=5
applications=0
fichier_creds="/etc/centreon/nextcloud_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <site> [options]

  <site>  Nom du serveur Nextcloud (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -b  Sous-répertoire d'installation (exemple : /nextcloud)
  -w  Espace libre avant WARNING, en Go (défaut 20)
  -c  Espace libre avant CRITICAL, en Go (défaut 5)
  -a  Signaler aussi les mises à jour d'applications en attente
  -C  Fichier d'identifiants (défaut /etc/centreon/nextcloud_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkb:w:c:aC:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        b) chemin="$OPTARG" ;;
        w) libre_warning="$OPTARG" ;;
        c) libre_critical="$OPTARG" ;;
        a) applications=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port libre_warning libre_critical delai; do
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
prefixe="Nextcloud ${hote}"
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

[[ -n "${NEXTCLOUD_JETON:-}" ]] && entete_curl "NC-Token: ${NEXTCLOUD_JETON}"

chemin="${chemin%/}"
appel_json "${chemin}/status.php" reponse "503"
IFS="$SEP" read -r installe maintenance migration version < <(jq -r '[.installed // "", .maintenance // false, .needsDbUpgrade // false, .versionstring // "?"] | map(tostring) | join("\u001f")' <<< "$reponse")
[[ -z "$installe" ]] && { echo "UNKNOWN - ${prefixe} : status.php ne décrit pas un Nextcloud"; exit $UNKNOWN; }
[[ "$installe" == "true" ]] || signaler $CRITICAL "installation inachevée"
[[ "$maintenance" == "true" ]] && signaler $CRITICAL "mode maintenance actif"
[[ "$migration" == "true" ]] && signaler $CRITICAL "base à mettre à niveau (occ upgrade)"
# En maintenance, l'API ne répond plus
if [[ -z "${NEXTCLOUD_JETON:-}" || "$maintenance" == "true" ]]; then conclure "version ${version}, en service (état public seul)"; fi
appel_json "${chemin}/ocs/v2.php/apps/serverinfo/api/v1/info?format=json&skipApps=false&skipUpdate=false" infos
IFS="$SEP" read -r libre nouvelle a_jour_apps fichiers comptes actifs cache_plein < <(jq -r '.ocs.data | [.nextcloud.system.freespace // "", (.nextcloud.system.update | if .available == true then (.available_version // "?") else "" end),
    .nextcloud.system.apps.num_updates_available // 0, .nextcloud.storage.num_files // 0, .nextcloud.storage.num_users // 0, .activeUsers.last24hours // .activeUsers.last1day // 0, (.server.php.opcache.cache_full // false)] | map(tostring) | join("\u001f")' <<< "$infos")
if [[ "$libre" =~ ^[0-9]+$ ]]; then
    libre_go=$((libre / 1073741824))
    if (( libre_go <= ${libre_critical%.*} )); then signaler $CRITICAL "plus que ${libre_go} Go libres"
    elif (( libre_go <= ${libre_warning%.*} )); then signaler $WARNING "plus que ${libre_go} Go libres"; fi
    mesure espace_libre "$libre" B
fi
[[ -n "$nouvelle" ]] && signaler $WARNING "version ${nouvelle} disponible (${version} installée)"
(( applications == 1 && a_jour_apps > 0 )) && signaler $WARNING "${a_jour_apps} application(s) à mettre à jour"
[[ "$cache_plein" == "true" ]] && signaler $WARNING "cache OPcache plein"
mesure comptes "$comptes"
mesure utilisateurs_actifs_24h "$actifs"
mesure fichiers "$fichiers"
mesure applications_a_mettre_a_jour "$a_jour_apps"
conclure "version ${version}, ${actifs} utilisateur(s) actif(s) sur ${comptes} en 24 h, ${fichiers} fichier(s)${libre_go:+, ${libre_go} Go libres}"
