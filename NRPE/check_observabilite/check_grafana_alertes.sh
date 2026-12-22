#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_grafana_alertes.sh
# Description : Contrôle l'alerting de Grafana : règles qui n'arrivent plus à
#               s'évaluer ou sans données, règles jamais évaluées, et alertes
#               en cours
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_grafana_alertes.sh <ip> [-p <n>] [-S] [-k] [-a]
#               [-x <valeur>] [-r <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une règle dont la requête échoue ne se déclenchera plus jamais, et rien ne la
# distingue d'une règle calme sur un tableau de bord. La sonde surveille donc
# d'abord les règles, puis les alertes qu'elles produisent.
#
# Contrôles :
#   - règle en erreur d'évaluation → CRITICAL
#   - règle sans données, ou dont la dernière évaluation date de plus de -r
#     secondes → WARNING
#   - alerte en cours → CRITICAL si son étiquette severity vaut critical,
#     WARNING sinon (sauf -a)
#   - règles en pause ignorées ; aucune règle → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/grafana_credentials.conf ;
# facultatif) :
# Jeton d'un compte de service, rôle Viewer :
#   GRAFANA_TOKEN="..."
#   GRAFANA_USER="..."
#   GRAFANA_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_grafana_alertes.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_grafana_alertes.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=3000
https=0
insecure=0
muet=0
exclusion=""
retard=900
fichier_creds="/etc/centreon/grafana_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Grafana Alerting (premier argument)
  -p  Port (défaut 3000)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -a  Ne pas remonter les alertes en cours, seulement l'état des règles
  -x  Expression régulière des règles à ignorer, sur leur nom
  -r  Âge maximal de la dernière évaluation, en secondes (défaut 900)
  -C  Fichier d'identifiants (défaut /etc/centreon/grafana_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skax:r:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        a) muet=1 ;;
        x) exclusion="$OPTARG" ;;
        r) retard="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port retard delai; do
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
prefixe="Grafana Alerting ${hote}"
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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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

if [[ -n "${GRAFANA_TOKEN:-}" ]]; then
    entete_curl "Authorization: Bearer ${GRAFANA_TOKEN}"
elif [[ -n "${GRAFANA_USER:-}" ]]; then
    compte_curl "$GRAFANA_USER" "${GRAFANA_PASS:-}"
else
    echo "UNKNOWN - GRAFANA_TOKEN ou GRAFANA_USER absent de ${fichier_creds}"
    exit $UNKNOWN
fi

appel_json "/api/prometheus/grafana/api/v1/rules" regles
total=0; en_erreur=0; sans_donnees=0; en_retard=0; alertes=0
maintenant=$(date +%s)
while IFS="$SEP" read -r nom sante etat_regle pause severite derniere actives erreur; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    [[ "$pause" == "true" ]] && continue
    total=$((total + 1))
    # « 0001-01-01 » : règle créée, pas encore évaluée
    age=0
    if [[ "$derniere" != 0001-* ]]; then
        epoque=$(date -d "$derniere" +%s 2>/dev/null) && age=$((maintenant - epoque))
    fi
    case $sante in
        err*) en_erreur=$((en_erreur + 1)); signaler $CRITICAL "règle ${nom} en erreur${erreur:+ : ${erreur}}"; continue ;;
        nodata) sans_donnees=$((sans_donnees + 1)); signaler $WARNING "règle ${nom} sans données"; continue ;;
    esac
    if (( age > ${retard%.*} )); then
        en_retard=$((en_retard + 1))
        signaler $WARNING "règle ${nom} pas évaluée depuis $(duree "$age")"
    fi
    if [[ "$etat_regle" == "firing" ]]; then
        alertes=$((alertes + 1))
        if (( muet == 0 )); then
            niveau=$WARNING
            [[ "${severite,,}" == "critical" || "${severite,,}" == "critique" ]] && niveau=$CRITICAL
            signaler "$niveau" "alerte ${nom} (${actives} instance(s))"
        fi
    fi
done < <(jq -r '.data.groups[]?.rules[]? | select(.type == "alerting")
    | [.name, .health, .state, .isPaused, .labels.severity // "", .lastEvaluation, (.alerts // [] | length), (.lastError // "" | .[0:120] | gsub("\n"; " "))]
    | map(tostring) | join("\u001f")' <<< "$regles")

(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune règle d'alerte active visible avec ce compte"; exit $UNKNOWN; }
mesure regles "$total"
mesure regles_en_erreur "$en_erreur" "" "" 1
mesure regles_sans_donnees "$sans_donnees" "" 1
mesure regles_en_retard "$en_retard" "" 1
mesure alertes "$alertes"
conclure "${total} règle(s) évaluée(s), ${alertes} alerte(s) en cours"
