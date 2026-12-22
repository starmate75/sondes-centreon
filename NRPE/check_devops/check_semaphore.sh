#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_semaphore.sh
# Description : Supervise un serveur Semaphore UI (Ansible, Terraform) :
#               disponibilité, modèles dont la dernière exécution a échoué et
#               tâches en attente
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_semaphore.sh <ip> [-p <n>] [-S] [-k] [-x <valeur>]
#               [-a <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Les playbooks planifiés dans Semaphore échouent sans prévenir si aucune
# alerte n'est configurée dans le projet. La sonde lit la dernière exécution de
# chaque modèle : une nouvelle exécution réussie efface l'alerte.
#
# Contrôles :
#   - injoignable → CRITICAL
#   - dernière exécution d'un modèle en échec → CRITICAL, avec sa date ;
#     arrêtée à la main → sans alerte
#   - tâche en attente depuis plus de -a minutes (défaut 30) → WARNING
#   - aucun projet visible → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/semaphore_credentials.conf)
# :
# Jeton d'API d'un compte membre des projets :
#   SEMAPHORE_TOKEN="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_semaphore.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_semaphore.sh $HOSTADDRESS$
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
exclusion=""
attente=30
fichier_creds="/etc/centreon/semaphore_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Semaphore (premier argument)
  -p  Port (défaut 3000)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -x  Expression régulière des modèles à ignorer, sous la forme projet/modèle
  -a  Attente d'une tâche avant WARNING, en minutes (défaut 30)
  -C  Fichier d'identifiants (défaut /etc/centreon/semaphore_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skx:a:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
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
for nombre in port attente delai; do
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
[[ -n "${SEMAPHORE_TOKEN:-}" ]] || { echo "UNKNOWN - SEMAPHORE_TOKEN absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Semaphore ${hote}"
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

entete_curl "Authorization: Bearer ${SEMAPHORE_TOKEN}"

appel "/api/ping" pong
[[ "${pong,,}" == *pong* ]] || { echo "UNKNOWN - ${prefixe} : /api/ping ne répond pas « pong », est-ce bien Semaphore ?"; exit $UNKNOWN; }
appel_json "/api/projects" projets
[[ "$(jq 'length' <<< "$projets")" == "0" ]] && { echo "UNKNOWN - ${prefixe} : aucun projet visible avec ce jeton"; exit $UNKNOWN; }
maintenant=$(date +%s)
total=0; en_echec=0; jamais=0
while IFS="$SEP" read -r identifiant projet; do
    [[ -z "$identifiant" ]] && continue
    appel_json "/api/project/${identifiant}/templates" modeles
    while IFS="$SEP" read -r modele statut cree fini; do
        [[ -z "$modele" ]] && continue
        nom="${projet}/${modele}"
        [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
        total=$((total + 1))
        case $statut in
            "") jamais=$((jamais + 1)) ;;
            error|failed) en_echec=$((en_echec + 1)); signaler $CRITICAL "${nom} en échec il y a $(duree $((maintenant - $(date -d "${fini:-$cree}" +%s))))" ;;
            waiting|waiting_confirmation)
                age=$((maintenant - $(date -d "$cree" +%s)))
                (( age > ${attente%.*} * 60 )) && signaler $WARNING "${nom} en attente depuis $(duree "$age")" ;;
        esac
    done < <(jq -r '.[] | [.name, .last_task.status // "", .last_task.created // "", .last_task.end // ""] | join("\u001f")' <<< "$modeles")
done < <(jq -r '.[] | [(.id | tostring), .name] | join("\u001f")' <<< "$projets")
mesure modeles "$total"
mesure modeles_en_echec "$en_echec" "" "" 1
conclure "$(jq 'length' <<< "$projets") projet(s), ${total} modèle(s) sans échec, dont ${jamais} jamais exécuté(s)"
