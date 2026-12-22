#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_consul_services.sh
# Description : Remonte les contrôles de santé en échec des services inscrits
#               dans HashiCorp Consul, et les services attendus qui n'y sont
#               plus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_consul_services.sh <ip> [-p <n>] [-S] [-k]
#               [-s <valeur>] [-x <valeur>] [-D <valeur>] [-C <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Consul retire de ses réponses DNS toute instance dont le contrôle échoue : le
# service continue avec moins d'instances, jusqu'à la dernière. Un service
# arrêté proprement se désinscrit, lui, et ne laisse aucune trace d'échec ; -s
# couvre ce cas.
#
# Contrôles :
#   - service dont toutes les instances sont en échec → CRITICAL ; une partie
#     seulement → WARNING
#   - contrôle de nœud en échec → WARNING
#   - service attendu (-s) absent du catalogue → CRITICAL
#
# Fichier d'identifiants (-C, défaut /etc/centreon/consul_credentials.conf ;
# facultatif) :
# Jeton ACL avec service:read et node:read, si les ACL sont actives :
#   CONSUL_TOKEN="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_consul_services.sh 192.0.2.10
#
#   Exiger deux services :
#   ./check_consul_services.sh 192.0.2.10 -s web,paiement
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_consul_services.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8500
https=0
insecure=0
attendus=""
exclusion=""
centre=""
fichier_creds="/etc/centreon/consul_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Consul services (premier argument)
  -p  Port (défaut 8500)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -s  Services qui doivent être inscrits et disponibles, séparés par des
      virgules
  -x  Expression régulière des services à ignorer
  -D  Centre de données à interroger (celui de l'agent par défaut)
  -C  Fichier d'identifiants (défaut /etc/centreon/consul_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Sks:x:D:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        s) attendus="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        D) centre="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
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
prefixe="Consul services ${hote}"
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

[[ -n "${CONSUL_TOKEN:-}" ]] && entete_curl "X-Consul-Token: ${CONSUL_TOKEN}"

suffixe=""
[[ -n "$centre" ]] && suffixe="?dc=${centre}"
appel_json "/v1/health/state/any${suffixe}" controles
appel_json "/v1/catalog/services${suffixe}" catalogue
total=$(jq 'length' <<< "$catalogue")
en_echec=0
while IFS="$SEP" read -r service malades instances texte; do
    [[ -z "$service" ]] && continue
    [[ -n "$exclusion" && "$service" =~ $exclusion ]] && continue
    en_echec=$((en_echec + 1))
    if (( malades >= instances )); then
        signaler $CRITICAL "${service} : ${malades} instance(s) sur ${instances} en échec (${texte})"
    else
        signaler $WARNING "${service} : ${malades} instance(s) sur ${instances} en échec (${texte})"
    fi
done < <(jq -r '[.[] | select(.ServiceName != "")] | group_by(.ServiceName)[]
    | . as $c | ([$c[] | select(.Status == "critical")]) as $k | select($k | length > 0)
    | [$c[0].ServiceName, ([$k[] | .Node + .ServiceID] | unique | length), ([$c[] | .Node + .ServiceID] | unique | length),
       ($k[0].Output // "" | if . == "" then $k[0].Name else . end | .[0:120] | gsub("\n"; " "))] | map(tostring) | join("\u001f")' <<< "$controles")
while IFS="$SEP" read -r noeud nom; do
    [[ -n "$noeud" ]] && signaler $WARNING "nœud ${noeud} : ${nom} en échec"
done < <(jq -r '.[] | select(.ServiceName == "" and .Status == "critical") | [.Node, .Name] | join("\u001f")' <<< "$controles")
IFS=',' read -r -a liste <<< "$attendus"
for service in "${liste[@]}"; do
    jq -e --arg s "$service" 'has($s)' <<< "$catalogue" >/dev/null || signaler $CRITICAL "service ${service} absent du catalogue"
done
mesure services "$total"
mesure services_en_echec "$en_echec" "" 1
conclure "${total} service(s) inscrit(s), aucun contrôle en échec"
