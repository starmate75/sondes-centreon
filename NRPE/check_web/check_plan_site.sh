#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_plan_site.sh
# Description : Contrôle le plan d'un site (sitemap.xml) et demande un
#               échantillon de ses pages : pages mortes, redirigées ou en
#               erreur
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_plan_site.sh <site> [-p <n>] [-H] [-k] [-b <valeur>]
#               [-n <n>] [-w <n>] [-c <n>] [-m <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un site dont l'accueil répond peut avoir perdu toutes ses autres pages :
# règle de réécriture disparue, module désactivé, base partielle. Le plan donne
# la liste des pages qui devraient exister ; un échantillon différent à chaque
# passage finit par toutes les voir.
#
# Contrôles :
#   - site ou plan injoignable → CRITICAL ; plan absent ou illisible → UNKNOWN
#   - moins de -m pages dans le plan → WARNING
#   - pages de l'échantillon en erreur (4xx, 5xx, sans réponse) ≥ -w / -c
#     (défaut 1 / 5)
#   - page redirigée → signalée dans le texte
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_plan_site.sh 192.0.2.10
#
#   Site public :
#   ./check_plan_site.sh www.exemple.fr -n 30
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_plan_site.sh $HOSTADDRESS$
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
chemin="/sitemap.xml"
echantillon=20
erreurs_warning=1
erreurs_critical=5
minimum=1
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <site> [options]

  <site>  Nom du site (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -b  Chemin du plan (défaut /sitemap.xml)
  -n  Nombre de pages demandées, tirées au hasard (défaut 20 ; 100 au plus)
  -w  Pages en erreur avant WARNING (défaut 1)
  -c  Pages en erreur avant CRITICAL (défaut 5)
  -m  Nombre minimal de pages dans le plan (défaut 1)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkb:n:w:c:m:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        b) chemin="$OPTARG" ;;
        n) echantillon="$OPTARG" ;;
        w) erreurs_warning="$OPTARG" ;;
        c) erreurs_critical="$OPTARG" ;;
        m) minimum="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port echantillon erreurs_warning erreurs_critical minimum delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Plan du site ${hote}"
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

(( ${echantillon%.*} > 100 )) && echantillon=100
options_curl+=(-L --max-redirs 3)
appel "$chemin" plan
# Adresses d'un plan ; un plan d'index renvoie vers d'autres plans
adresses() { tr -d '\r\n' <<< "$1" | grep -oE '<loc>[^<]*</loc>' | sed -E 's#</?loc>##g; s#<!\[CDATA\[|\]\]>##g; s/&amp;/\&/g; s/^ +| +$//g'; }
if [[ "$plan" == *"<sitemapindex"* ]]; then
    mapfile -t sous_plans < <(adresses "$plan" | shuf)
    lus=" (5 sous-plans lus sur ${#sous_plans[@]})"
    (( ${#sous_plans[@]} <= 5 )) && lus=""
    sous_plans=("${sous_plans[@]:0:5}")
    pages=""
    for sous_plan in "${sous_plans[@]}"; do
        contenu=$(curl -s --compressed --max-time "$delai" "${options_curl[@]}" "$sous_plan" 2>/dev/null)
        [[ "$contenu" == *"<urlset"* ]] || { signaler $WARNING "sous-plan illisible : ${sous_plan}"; continue; }
        pages+="$(adresses "$contenu")"$'\n'
    done
elif [[ "$plan" == *"<urlset"* ]]; then pages=$(adresses "$plan")
else echo "UNKNOWN - ${prefixe} : ${chemin} n'est pas un plan de site"; exit $UNKNOWN; fi
total=$(grep -c '^http' <<< "$pages")
(( total < ${minimum%.*} )) && signaler $WARNING "${total} page(s) dans le plan, ${minimum} attendue(s) au moins"
reste=$((BUDGET - SECONDS))
# Six demandes à la fois
resultats=$(grep '^http' <<< "$pages" | shuf | head -n "${echantillon%.*}" | timeout "$reste" xargs -r -d '\n' -P 6 -I{} \
    curl -s -o /dev/null --max-time "$delai" -w '%{http_code} %{url_effective}\n' {} 2>/dev/null)
demandees=$(grep -c . <<< "$resultats")
fautives=$(awk '$1 == "000" || $1 >= 400' <<< "$resultats")
erreurs=$(grep -c . <<< "$fautives")
redirigees=$(awk '$1 >= 300 && $1 < 400' <<< "$resultats" | grep -c .)
comparer "$erreurs" "$erreurs_warning" "$erreurs_critical" "${erreurs} page(s) en erreur sur ${demandees} : $(head -3 <<< "$fautives" | awk '{ printf "%s%s (%s)", (NR > 1) ? ", " : "", substr($2, 1, 90), ($1 == "000") ? "sans réponse" : $1 }')"
mesure pages "$total"
mesure pages_demandees "$demandees"
mesure pages_en_erreur "$erreurs" "" "$erreurs_warning" "$erreurs_critical"
texte=""
(( redirigees > 0 )) && texte=", ${redirigees} redirigée(s)"
conclure "${total} page(s) dans le plan${lus:-}, ${demandees} demandée(s) sans erreur${texte}"
