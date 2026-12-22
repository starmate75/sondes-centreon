#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_gitlab_pipelines.sh
# Description : Contrôle le dernier pipeline de la branche par défaut des
#               projets GitLab : échec, ou attente anormale faute de runner
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_gitlab_pipelines.sh <ip> [-p <n>] [-H] [-k]
#               [-P <valeur>] [-j <n>] [-n <n>] [-x <valeur>] [-a <n>]
#               [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Sur la branche par défaut, un pipeline rouge bloque les livraisons de toute
# l'équipe, et chacun suppose que quelqu'un d'autre s'en occupe. Seul le
# dernier pipeline terminé ou en cours compte ; les branches de travail sont
# ignorées.
#
# Contrôles :
#   - dernier pipeline en échec → WARNING, avec le projet et son ancienneté
#   - pipeline en attente depuis plus de -a minutes (défaut 30) → WARNING
#     (aucun runner disponible)
#   - projet demandé par -P introuvable avec ce jeton → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/gitlab_credentials.conf) :
# Jeton d'accès, portée read_api :
#   GITLAB_TOKEN="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_gitlab_pipelines.sh 192.0.2.10
#
#   Deux projets précis :
#   ./check_gitlab_pipelines.sh 192.0.2.10 -P infra/ansible,web/boutique
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_gitlab_pipelines.sh $HOSTADDRESS$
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
projets=""
jours=7
maximum=40
exclusion=""
attente=30
fichier_creds="/etc/centreon/gitlab_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur GitLab pipelines (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -P  Projets à contrôler (chemin complet ou identifiant), séparés par des
      virgules ; par défaut, ceux actifs récemment
  -j  Sans -P : projets actifs dans les j derniers jours (défaut 7)
  -n  Sans -P : nombre maximal de projets contrôlés (défaut 40)
  -x  Expression régulière des projets à ignorer, sur leur chemin
  -a  Attente d'un pipeline avant WARNING, en minutes (défaut 30)
  -C  Fichier d'identifiants (défaut /etc/centreon/gitlab_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:HkP:j:n:x:a:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        P) projets="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        n) maximum="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        a) attente="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port jours maximum attente delai; do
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
[[ -n "${GITLAB_TOKEN:-}" ]] || { echo "UNKNOWN - GITLAB_TOKEN absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="GitLab pipelines ${hote}"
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

entete_curl "PRIVATE-TOKEN: ${GITLAB_TOKEN}"

maintenant=$(date +%s)
if [[ -n "$projets" ]]; then
    liste=$(tr ',' '\n' <<< "$projets")
else
    appel_json "/api/v4/projects?simple=true&archived=false&order_by=last_activity_at&per_page=${maximum%.*}&last_activity_after=$(date -u -d "-${jours%.*} days" +%FT%TZ)" reponse
    liste=$(jq -r '.[].path_with_namespace' <<< "$reponse")
fi
total=0; en_echec=0; sans_pipeline=0
while read -r projet; do
    [[ -z "$projet" ]] && continue
    [[ -n "$exclusion" && "$projet" =~ $exclusion ]] && continue
    # 403 et 404 : CI désactivée, ou aucun pipeline sur la branche par défaut
    appel "/api/v4/projects/${projet//\//%2F}/pipelines/latest" pipeline "403 404"
    if [[ "$code_http" != "200" ]]; then
        if [[ -n "$projets" ]] && [[ "$(jq -r '.message // empty' <<< "$pipeline" 2>/dev/null)" == *"Project Not Found"* ]]; then
            signaler $UNKNOWN "projet ${projet} introuvable avec ce jeton"
        fi
        sans_pipeline=$((sans_pipeline + 1))
        continue
    fi
    total=$((total + 1))
    IFS="$SEP" read -r statut branche quand < <(jq -r '[.status, .ref, .updated_at] | map(tostring) | join("\u001f")' <<< "$pipeline")
    age=$((maintenant - $(date -d "$quand" +%s 2>/dev/null || echo "$maintenant")))
    case $statut in
        failed) en_echec=$((en_echec + 1)); signaler $WARNING "${projet} (${branche}) en échec depuis $(duree "$age")" ;;
        pending|waiting_for_resource|created)
            (( age > ${attente%.*} * 60 )) && signaler $WARNING "${projet} (${branche}) en attente depuis $(duree "$age"), aucun runner disponible ?" ;;
    esac
done <<< "$liste"
mesure projets "$total"
mesure pipelines_en_echec "$en_echec" "" 1
conclure "${total} projet(s) dont le dernier pipeline n'est pas en échec, ${sans_pipeline} sans pipeline"
