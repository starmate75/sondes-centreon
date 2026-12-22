#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_jenkins_jobs.sh
# Description : Contrôle les travaux d'un serveur Jenkins, dossiers compris :
#               dernière exécution en échec, instable, ou bloquée bien au-delà
#               de sa durée habituelle
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_jenkins_jobs.sh <ip> [-p <n>] [-S] [-k] [-i <valeur>]
#               [-x <valeur>] [-j <n>] [-b <valeur>] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La sonde lit tous les travaux en un seul appel, jusqu'à quatre niveaux de
# dossiers (les branches d'un pipeline multibranche comptent pour un niveau).
# Les travaux désactivés sont ignorés.
#
# Contrôles :
#   - dernière exécution terminée en échec → CRITICAL ; instable → WARNING ;
#     interrompue à la main → sans alerte
#   - exécution en cours depuis plus de trois fois sa durée estimée, et plus
#     d'une heure → WARNING
#   - aucun succès depuis -j jours (facultatif) → WARNING
#   - aucun travail visible → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/jenkins_credentials.conf ;
# facultatif) :
# Jeton d'API d'un compte avec Job/Read :
#   JENKINS_USER="..."
#   JENKINS_TOKEN="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_jenkins_jobs.sh 192.0.2.10
#
#   Livraisons de production seulement, avec un succès par jour :
#   ./check_jenkins_jobs.sh 192.0.2.10 -i '^prod/' -j 1
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_jenkins_jobs.sh $HOSTADDRESS$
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
inclusion=""
exclusion=""
jours=0
chemin=""
fichier_creds="/etc/centreon/jenkins_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Jenkins travaux (premier argument)
  -p  Port (défaut 8080)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -i  Expression régulière des travaux à contrôler, sur leur chemin (tous par
      défaut)
  -x  Expression régulière des travaux à ignorer, sur leur chemin
  -j  Jours sans succès avant WARNING (défaut 0 : pas de contrôle)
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

while getopts "p:Ski:x:j:b:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        i) inclusion="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        j) jours="$OPTARG" ;;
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
for nombre in port jours delai; do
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
prefixe="Jenkins travaux ${hote}"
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

[[ -n "${JENKINS_USER:-}" ]] && compte_curl "$JENKINS_USER" "${JENKINS_TOKEN:-}"

base_url+="${chemin%/}"
champs="name,color,buildable,lastCompletedBuild%5Bnumber,result,timestamp%5D,lastSuccessfulBuild%5Btimestamp%5D,lastBuild%5Bnumber,building,timestamp,estimatedDuration%5D"
arbre="jobs%5B${champs}%5D"
for _ in 1 2 3; do arbre="jobs%5B${champs},${arbre}%5D"; done
appel_json "/api/json?tree=${arbre}" reponse
maintenant=$(date +%s)
total=0; en_echec=0; instables=0; en_cours=0
while IFS="$SEP" read -r nom resultat numero quand succes actif debut estimee; do
    [[ -z "$nom" ]] && continue
    [[ -n "$inclusion" && ! "$nom" =~ $inclusion ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    case $resultat in
        FAILURE) en_echec=$((en_echec + 1)); signaler $CRITICAL "${nom} n° ${numero} en échec depuis $(duree $((maintenant - quand / 1000)))" ;;
        UNSTABLE) instables=$((instables + 1)); signaler $WARNING "${nom} n° ${numero} instable" ;;
    esac
    if [[ "$actif" == "true" ]]; then
        en_cours=$((en_cours + 1))
        ecoule=$((maintenant - debut / 1000))
        (( ecoule > 3600 && estimee > 0 && ecoule > estimee * 3 / 1000 )) && signaler $WARNING "${nom} en cours depuis $(duree "$ecoule"), $(duree $((estimee / 1000))) d'habitude"
    fi
    if (( ${jours%.*} > 0 && maintenant - succes / 1000 > ${jours%.*} * 86400 )); then
        [[ "$succes" == "0" ]] && signaler $WARNING "${nom} : aucun succès connu" || signaler $WARNING "${nom} : aucun succès depuis $(duree $((maintenant - succes / 1000)))"
    fi
done < <(jq -r 'def travaux($p): .jobs[]? | ($p + .name) as $n | if has("jobs") then travaux($n + "/") else . + {chemin: $n} end;
    travaux("") | select(.buildable == true)
    | [.chemin, .lastCompletedBuild.result // "", .lastCompletedBuild.number // 0, .lastCompletedBuild.timestamp // 0, .lastSuccessfulBuild.timestamp // 0,
       .lastBuild.building // false, .lastBuild.timestamp // 0, .lastBuild.estimatedDuration // 0] | map(tostring) | join("\u001f")' <<< "$reponse")
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun travail visible avec ce compte et ces filtres"; exit $UNKNOWN; }
mesure travaux "$total"
mesure travaux_en_echec "$en_echec" "" "" 1
mesure travaux_instables "$instables" "" 1
mesure travaux_en_cours "$en_cours"
conclure "${total} travail(aux) sans échec, ${en_cours} en cours"
