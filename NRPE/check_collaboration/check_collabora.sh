#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_collabora.sh
# Description : Supervise un serveur Collabora Online (bureautique de
#               Nextcloud, ownCloud…) : découverte, capacités et conversion
#               réelle d'un document
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_collabora.sh <ip> [-p <n>] [-H] [-k] [-s] [-w <n>]
#               [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Collabora peut répondre à la découverte sans plus pouvoir ouvrir un seul
# document : modèles système absents, mémoire partagée épuisée, polices
# disparues. La sonde lui fait convertir une ligne de texte en PDF et vérifie
# que le résultat en est bien un.
#
# Contrôles :
#   - injoignable, ou page de découverte vide → CRITICAL
#   - conversion en échec, ou résultat qui n'est pas un PDF → CRITICAL ;
#     conversion interdite au poller → UNKNOWN
#   - temps de conversion ≥ -w / -c ms (défaut 5000 / 15000)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_collabora.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_collabora.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=9980
https=1
insecure=0
sans_conversion=0
temps_warning=5000
temps_critical=15000
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Collabora (premier argument)
  -p  Port (défaut 9980)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -s  Ne pas demander de conversion (réservée aux adresses autorisées par
      net.post_allow)
  -w  Temps de conversion avant WARNING, en ms (défaut 5000)
  -c  Temps de conversion avant CRITICAL, en ms (défaut 15000)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hksw:c:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        s) sans_conversion=1 ;;
        w) temps_warning="$OPTARG" ;;
        c) temps_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port temps_warning temps_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Collabora ${hote}"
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

appel "/hosting/discovery" decouverte
formats=$(grep -oE ' ext="[^"]+"' <<< "$decouverte" | sort -u | wc -l)
(( formats == 0 )) && { echo "CRITICAL - ${prefixe} : page de découverte vide, aucun format pris en charge"; exit $CRITICAL; }
appel_json "/hosting/capabilities" capacites
version=$(jq -r '.productVersion // "?"' <<< "$capacites")
mesure formats "$formats"
(( sans_conversion == 1 )) && conclure "version ${version}, ${formats} formats pris en charge"
debut=$(date +%s%N)
# La première conversion après un redémarrage peut demander une vingtaine de secondes
resultat=$(printf 'Controle de supervision\n' | curl -s -S --max-time 30 "${options_curl[@]}" -F 'data=@-;filename=essai.txt;type=text/plain' -w '\n%{http_code}' "${base_url}/cool/convert-to/pdf" 2>/dev/null | tr -d '\0' | LC_ALL=C sed -n '1p;$p')
temps=$(( ($(date +%s%N) - debut) / 1000000 ))
code_conversion=$(tail -1 <<< "$resultat")
case $code_conversion in
    200) [[ "$resultat" == %PDF-* ]] || signaler $CRITICAL "conversion acceptée, mais le résultat n'est pas un PDF" ;;
    401|403) signaler $UNKNOWN "conversion interdite à cette adresse (net.post_allow), ou option -s" ;;
    *) signaler $CRITICAL "conversion en échec (HTTP ${code_conversion:-000})" ;;
esac
comparer "$temps" "$temps_warning" "$temps_critical" "conversion en ${temps} ms"
mesure temps_conversion "$temps" ms "$temps_warning" "$temps_critical"
conclure "version ${version}, ${formats} formats, texte converti en PDF en ${temps} ms"
