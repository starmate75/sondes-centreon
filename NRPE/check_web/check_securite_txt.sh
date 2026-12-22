#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_securite_txt.sh
# Description : Contrôle le fichier security.txt d'un site (RFC 9116) :
#               présence, contact et date d'expiration
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_securite_txt.sh <site> [-p <n>] [-H] [-k] [-w <n>]
#               [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Ce fichier dit à qui signaler une faille. La norme lui impose une date
# d'expiration ; une fois dépassée, il ne vaut plus rien, et rien ne le
# rappelle.
#
# Contrôles :
#   - site injoignable → CRITICAL ; fichier absent → WARNING
#   - expiration dépassée ou dans moins de -c jours (défaut 7) → CRITICAL ;
#     moins de -w jours (défaut 30) → WARNING
#   - champ Contact ou Expires absent → WARNING
#   - page HTML servie à la place du fichier → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_securite_txt.sh 192.0.2.10
#
#   Site public :
#   ./check_securite_txt.sh www.exemple.fr
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_securite_txt.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=443
https=1
insecure=0
jours_warning=30
jours_critical=7
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <site> [options]

  <site>  Nom du site (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -w  Jours avant expiration pour WARNING (défaut 30)
  -c  Jours avant expiration pour CRITICAL (défaut 7)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkw:c:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        w) jours_warning="$OPTARG" ;;
        c) jours_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port jours_warning jours_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="security.txt ${hote}"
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

options_curl+=(-L --max-redirs 3)
appel "/.well-known/security.txt" fichier "404 410"
if [[ "$code_http" != "200" ]]; then echo "WARNING - ${prefixe} : fichier absent (HTTP ${code_http})"; exit $WARNING; fi
fichier=${fichier//$'\r'/}
if grep -qiE '<html|<!doctype' <<< "$fichier"; then echo "WARNING - ${prefixe} : une page HTML est servie à la place du fichier"; exit $WARNING; fi
contacts=$(grep -ciE '^contact:[[:space:]]*[^[:space:]]' <<< "$fichier")
(( contacts == 0 )) && signaler $WARNING "aucun champ Contact"
expiration=$(grep -im1 '^expires:' <<< "$fichier" | sed 's/^[^:]*:[[:space:]]*//')
texte=""
if [[ -z "$expiration" ]]; then signaler $WARNING "champ Expires absent"
elif ! fin=$(LC_ALL=C date -d "$expiration" +%s 2>/dev/null); then signaler $WARNING "date d'expiration illisible (${expiration:0:40})"
else
    restant=$(( (fin - $(date +%s)) / 86400 ))
    quand=$(date -d "@${fin}" +%d/%m/%Y)
    if (( fin < $(date +%s) )); then signaler $CRITICAL "fichier expiré depuis le ${quand}"
    elif (( restant < ${jours_critical%.*} )); then signaler $CRITICAL "expire dans ${restant} j (${quand})"
    elif (( restant < ${jours_warning%.*} )); then signaler $WARNING "expire dans ${restant} j (${quand})"; fi
    mesure jours_restants "$restant" j
    texte=", valable jusqu'au ${quand}"
fi
conclure "${contacts} contact(s)${texte}"
