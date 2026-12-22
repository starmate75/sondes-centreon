#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vercel.sh
# Description : Vérifie que le dernier déploiement de production d'un projet
#               Vercel a réussi
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_vercel.sh <projet> [-u <valeur>] [-x <valeur>]
#               [-e <valeur>] [-j <n>] [-b <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un déploiement raté ne coupe pas le site : l'ancienne version reste en ligne,
# et le correctif attendu n'y est pas.
#
# Contrôles :
#   - dernier déploiement de production en erreur → CRITICAL
#   - construction en cours ou en file depuis plus de -b minutes (défaut 30) →
#     WARNING
#   - dernier succès plus vieux que -j jours (facultatif) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/vercel_credentials.conf) :
# Jeton d'accès :
#   VERCEL_JETON="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_vercel.sh boutique
#
#   Projet d'une équipe :
#   ./check_vercel.sh boutique -e team_xxxxxxxx
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_vercel.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://api.vercel.com"
relais=""
equipe=""
jours=""
bloque=30
fichier_creds="/etc/centreon/vercel_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <projet> [options]

  <projet>  Projet Vercel : nom ou identifiant prj_… (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut https://api.vercel.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -e  Identifiant de l'équipe, team_… (obligatoire si le projet appartient à
      une équipe)
  -j  Âge maximal du dernier déploiement réussi, en jours (facultatif)
  -b  Durée d'une construction avant de la juger bloquée, en minutes (défaut
      30)
  -C  Fichier d'identifiants (défaut /etc/centreon/vercel_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:e:j:b:C:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        e) equipe="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        b) bloque="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Projet Vercel : nom ou identifiant prj_… : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<projet> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in jours bloque delai; do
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
[[ -n "${VERCEL_JETON:-}" ]] || { echo "UNKNOWN - VERCEL_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

base_url="${url%/}"
prefixe="Vercel ${hote}"
options_curl=(-L --compressed --max-redirs 3 -A "sonde-supervision")
[[ -n "$relais" ]] && options_curl+=(--proxy "$relais")
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=(); critiques_vus=0
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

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
        echo "UNKNOWN - ${prefixe} : source injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $UNKNOWN
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    # Une page d'erreur HTML n'apprend rien : seul son titre est gardé
    if [[ "$contenu_appel" == *"<html"* ]]; then contenu_appel=$(tr '\n' ' ' <<< "$contenu_appel" | sed -n 's:.*<title>\([^<]*\)</title>.*:\1:p'); fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403|429) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), identifiants ou quota à vérifier"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, argument ou droits à vérifier"; exit $UNKNOWN ;;
        *) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $UNKNOWN ;;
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
# qui l'emporte sur WARNING. Les CRITICAL passent en tête de la sortie, qui
# n'affiche que les dix premiers problèmes
signaler() {
    local -a gravites=(0 1 3 2)
    (( gravites[$1] > gravites[etat] )) && etat=$1
    if (( $1 == CRITICAL )); then
        problemes=("${problemes[@]:0:critiques_vus}" "$2" "${problemes[@]:critiques_vus}")
        critiques_vus=$((critiques_vus + 1))
    else
        problemes+=("$2")
    fi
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

entete_curl "Authorization: Bearer ${VERCEL_JETON}"

[[ "$hote" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "UNKNOWN - Projet invalide : ${hote}"; exit $UNKNOWN; }
cle_projet="app"; [[ "$hote" == prj_* ]] && cle_projet="projectId"
appel_json "/v6/deployments?${cle_projet}=${hote}&target=production&limit=50${equipe:+&teamId=${equipe}}" reponse
IFS="$SEP" read -r statut motif age branche age_succes < <(jq -r '[.deployments[] | select((.state // .readyState) != "CANCELED")] as $d | $d[0] // empty
    | [(.state // .readyState), ((.errorMessage // "") | .[0:130]), (now - (.created / 1000) | floor), (.meta.githubCommitRef // .meta.gitlabCommitRef // "?"), ([$d[] | select((.state // .readyState) == "READY")][0] | if . then (now - ((.ready // .created) / 1000) | floor) else "" end)] | map(tostring) | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
[[ -z "$statut" ]] && { echo "UNKNOWN - ${prefixe} : aucun déploiement de production visible"; exit $UNKNOWN; }
case $statut in
    READY) ;;
    ERROR) signaler $CRITICAL "dernier déploiement en échec il y a $(duree "$age")${motif:+ : ${motif}}" ;;
    *) (( age > ${bloque%.*} * 60 )) && signaler $WARNING "déploiement ${statut} depuis $(duree "$age")" ;;
esac
if [[ -z "$age_succes" ]]; then signaler $CRITICAL "aucun déploiement réussi parmi les derniers"
else
    [[ -n "$jours" ]] && (( age_succes > ${jours%.*} * 86400 )) && signaler $WARNING "dernier déploiement réussi il y a $(duree "$age_succes") (maximum ${jours} j)"
    mesure age_dernier_succes "$age_succes" "s" "${jours:+$((${jours%.*} * 86400))}"
fi
conclure "branche ${branche}, dernier succès il y a $(duree "${age_succes:-0}")$([[ "$statut" != "READY" ]] && echo ", déploiement ${statut} en cours")"
