#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sonarqube_qualite.sh
# Description : Contrôle la barrière de qualité (Quality Gate) des projets
#               SonarQube et repère ceux qui ne sont plus analysés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_sonarqube_qualite.sh <ip> [-p <n>] [-S] [-k]
#               [-P <valeur>] [-x <valeur>] [-j <n>] [-b <valeur>]
#               [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La barrière de qualité ne bloque une livraison que si la chaîne d'intégration
# l'attend, ce qui est rarement le cas. La sonde signale les projets passés au
# rouge avec les conditions non tenues, et, avec -j, ceux dont l'analyse a
# disparu de la chaîne.
#
# Contrôles :
#   - barrière en échec (ERROR) → WARNING, avec les mesures en cause
#   - dernière analyse plus vieille que -j jours (facultatif) → WARNING
#   - projet jamais analysé → compté à part, sans alerte
#   - aucun projet visible → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/sonarqube_credentials.conf)
# :
# Jeton utilisateur, droit Browse sur les projets :
#   SONAR_TOKEN="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_sonarqube_qualite.sh 192.0.2.10
#
#   Un projet, à analyser chaque semaine :
#   ./check_sonarqube_qualite.sh 192.0.2.10 -P boutique -j 7
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_sonarqube_qualite.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=9000
https=0
insecure=0
projets=""
exclusion=""
jours=0
chemin=""
fichier_creds="/etc/centreon/sonarqube_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur SonarQube qualité (premier argument)
  -p  Port (défaut 9000)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -P  Clés des projets à contrôler, séparées par des virgules (tous par défaut)
  -x  Expression régulière des projets à ignorer, sur leur clé
  -j  Âge maximal de la dernière analyse, en jours (défaut 0 : pas de contrôle)
  -b  Préfixe d'URL de SonarQube, par exemple /sonar (vide par défaut)
  -C  Fichier d'identifiants (défaut /etc/centreon/sonarqube_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:SkP:x:j:b:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        P) projets="$OPTARG" ;;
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
[[ -n "${SONAR_TOKEN:-}" ]] || { echo "UNKNOWN - SONAR_TOKEN absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="SonarQube qualité ${hote}"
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

compte_curl "$SONAR_TOKEN" ""

base_url+="${chemin%/}"
maintenant=$(date +%s)
liste=""
if [[ -n "$projets" ]]; then
    liste=$(tr ',' '\n' <<< "$projets")
else
    page=1
    while (( page <= 10 )); do
        appel_json "/api/components/search?qualifiers=TRK&ps=500&p=${page}" reponse
        liste+=$(jq -r '.components[].key' <<< "$reponse")$'\n'
        (( $(jq '.components | length' <<< "$reponse") < 500 )) && break
        page=$((page + 1))
    done
fi
total=0; en_echec=0; jamais=0; examines=0
while read -r cle; do
    [[ -z "$cle" ]] && continue
    [[ -n "$exclusion" && "$cle" =~ $exclusion ]] && continue
    # Un appel par projet : s'arrêter avant la coupure de Centreon, et le dire
    if (( SECONDS > BUDGET - 5 )); then
        signaler $UNKNOWN "temps écoulé après ${examines} projet(s), réduire avec -P ou -x"
        break
    fi
    examines=$((examines + 1))
    appel_json "/api/qualitygates/project_status" barriere "404" -G --data-urlencode "projectKey=${cle}"
    if [[ "$code_http" == "404" ]]; then signaler $UNKNOWN "projet ${cle} introuvable"; continue; fi
    statut=$(jq -r '.projectStatus.status' <<< "$barriere")
    [[ "$statut" == "NONE" ]] && { jamais=$((jamais + 1)); continue; }
    total=$((total + 1))
    if [[ "$statut" == "ERROR" ]]; then
        en_echec=$((en_echec + 1))
        causes=$(jq -r '[.projectStatus.conditions[] | select(.status == "ERROR") | "\(.metricKey) \(.actualValue // "?")"] | join(", ") | .[0:120]' <<< "$barriere")
        signaler $WARNING "${cle} sous la barrière de qualité (${causes})"
    fi
    if (( ${jours%.*} > 0 )); then
        appel_json "/api/project_analyses/search?ps=1" analyses "" -G --data-urlencode "project=${cle}"
        quand=$(jq -r '.analyses[0].date // empty' <<< "$analyses")
        [[ -z "$quand" ]] && continue
        age=$((maintenant - $(date -d "$quand" +%s)))
        (( age > ${jours%.*} * 86400 )) && signaler $WARNING "${cle} pas analysé depuis $(duree "$age")"
    fi
done <<< "$liste"
(( examines == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun projet visible avec ce jeton"; exit $UNKNOWN; }
mesure projets "$total"
mesure projets_en_echec "$en_echec" "" 1
conclure "${total} projet(s) au-dessus de la barrière de qualité, ${jamais} jamais analysé(s)"
