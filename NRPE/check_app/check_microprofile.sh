#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_microprofile.sh
# Description : Supervise une application Quarkus, Open Liberty, Payara ou
#               WildFly par la norme MicroProfile Health : contrôles en échec
#               et disponibilité
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_microprofile.sh <ip> [-p <n>] [-S] [-k] [-b <valeur>]
#               [-n <n>] [-x <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La norme MicroProfile Health est commune à tous ces serveurs Java. Une
# application qui ne déclare aucun contrôle répond toujours UP, même sans sa
# base : -n l'empêche de passer pour saine.
#
# Contrôles :
#   - injoignable, ou contrôle DOWN → CRITICAL, avec son nom et ses données
#   - moins de -n contrôles déclarés → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_microprofile.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_microprofile.sh $HOSTADDRESS$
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
chemin="/health"
minimum=0
exclusion=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur de l'application (premier argument)
  -p  Port (défaut 8080)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -b  Chemin de l'état de santé (défaut /health ; /q/health pour Quarkus)
  -n  Nombre minimal de contrôles déclarés par l'application (défaut 0)
  -x  Expression régulière des contrôles à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skb:n:x:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        b) chemin="$OPTARG" ;;
        n) minimum="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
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

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="MicroProfile ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
perfdata=""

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
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), authentification exigée"; exit $UNKNOWN ;;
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

appel_json "$chemin" sante "503"
statut=$(jq -r 'objects | .status // .outcome // empty' <<< "$sante")
[[ -z "$statut" ]] && { echo "UNKNOWN - ${prefixe} : état absent de ${chemin}"; exit $UNKNOWN; }
total=0; ignores=0
while IFS="$SEP" read -r nom etat_controle donnees; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    [[ "$etat_controle" == "UP" ]] && continue
    if [[ -n "$exclusion" && "$nom" =~ $exclusion ]]; then ignores=$((ignores + 1)); continue; fi
    signaler $CRITICAL "contrôle ${nom} en échec${donnees:+ : ${donnees}}"
done < <(jq -r '.checks[]? | [.name, .status // .state // "?", (.data // {} | to_entries | map("\(.key) \(.value)") | join(", ") | .[0:140] | gsub("\n"; " "))] | join("\u001f")' <<< "$sante")
[[ "$statut" != "UP" && ${#problemes[@]} -eq 0 && "$ignores" == "0" ]] && signaler $CRITICAL "état ${statut}"
(( total < ${minimum%.*} )) && signaler $WARNING "${total} contrôle(s) déclaré(s), ${minimum} attendu(s) au moins"
mesure controles "$total"
mesure controles_en_echec "${#problemes[@]}" "" "" 1
conclure "état ${statut}, ${total} contrôle(s) en ordre"
