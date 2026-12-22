#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_n8n.sh
# Description : Supervise un serveur d'automatisation n8n : base accessible,
#               exécutions en échec et automatisations désactivées
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_n8n.sh <ip> [-p <n>] [-S] [-k] [-f <n>] [-w <n>]
#               [-c <n>] [-e <valeur>] [-x <valeur>] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une automatisation qui échoue ne prévient personne tant qu'on n'a pas
# construit une automatisation d'erreur. Une autre, désactivée le temps d'un
# essai, reste facilement oubliée ainsi : -e la surveille. Sans clé, seule la
# santé du serveur est contrôlée.
#
# Contrôles :
#   - injoignable, ou base inaccessible → CRITICAL
#   - exécutions en échec sur -f minutes ≥ -w / -c (défaut 1 / 10), avec le nom
#     des automatisations
#   - automatisation exigée (-e) absente ou désactivée → CRITICAL
#
# Fichier d'identifiants (-C, défaut /etc/centreon/n8n_credentials.conf ;
# facultatif) :
# Clé créée dans Settings > n8n API ; droits de lecture execution et workflow :
#   N_CLE="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_n8n.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_n8n.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=5678
https=0
insecure=0
minutes=60
echecs_warning=1
echecs_critical=10
exigees=""
exclusion=""
fichier_creds="/etc/centreon/n8n_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur n8n (premier argument)
  -p  Port (défaut 5678)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -f  Période d'observation des exécutions, en minutes (défaut 60)
  -w  Exécutions en échec sur la période avant WARNING (défaut 1)
  -c  Exécutions en échec sur la période avant CRITICAL (défaut 10)
  -e  Automatisations qui doivent être actives, séparées par des virgules (leur
      nom)
  -x  Expression régulière des automatisations à ignorer
  -C  Fichier d'identifiants (défaut /etc/centreon/n8n_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skf:w:c:e:x:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        f) minutes="$OPTARG" ;;
        w) echecs_warning="$OPTARG" ;;
        c) echecs_critical="$OPTARG" ;;
        e) exigees="$OPTARG" ;;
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
for nombre in port minutes echecs_warning echecs_critical delai; do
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
prefixe="n8n ${hote}"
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

[[ -n "${N8N_CLE:-}" ]] && entete_curl "X-N8N-API-KEY: ${N8N_CLE}"

appel "/healthz/readiness" sante "503"
[[ "$code_http" == "200" ]] || signaler $CRITICAL "pas prêt, base inaccessible ou migration en cours"
[[ -z "${N8N_CLE:-}" ]] && conclure "en service, base accessible (sans clé d'API, exécutions non contrôlées)"
appel_json "/api/v1/workflows?limit=250" flux
IFS=',' read -r -a liste <<< "$exigees"
for nom in "${liste[@]}"; do
    case $(jq -r --arg n "$nom" '[.data[] | select(.name == $n)] | if length == 0 then "absente" elif any(.active) then "active" else "inactive" end' <<< "$flux") in
        absente) signaler $CRITICAL "automatisation « ${nom} » absente" ;;
        inactive) signaler $CRITICAL "automatisation « ${nom} » désactivée" ;;
    esac
done
appel_json "/api/v1/executions?status=error&limit=250" executions
IFS="$SEP" read -r echecs noms_fautifs < <(jq -r --argjson d "$(( $(date +%s) - ${minutes%.*} * 60 ))" --arg x "$exclusion" --slurpfile w <(printf '%s' "$flux") '
    ($w[0].data | map({key: (.id | tostring), value: .name}) | from_entries) as $noms
    | [.data[] | select((.startedAt // "1970-01-01T00:00:00.000Z" | sub("\\.[0-9]+Z$"; "Z") | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) >= $d)
        | ($noms[.workflowId | tostring] // "?") | select($x == "" or (test($x) | not))]
    | [(length | tostring), (group_by(.) | map([length, .[0]]) | sort_by(-.[0]) | .[:4] | map("\(.[1]) \(.[0])") | join(", "))] | join("\u001f")' <<< "$executions")
comparer "$echecs" "$echecs_warning" "$echecs_critical" "${echecs} exécution(s) en échec en ${minutes} min : ${noms_fautifs}"
actives=$(jq '[.data[] | select(.active)] | length' <<< "$flux")
mesure automatisations_actives "$actives"
mesure executions_en_echec "$echecs" "" "$echecs_warning" "$echecs_critical"
conclure "${actives} automatisation(s) active(s), ${echecs} exécution(s) en échec en ${minutes} min"
