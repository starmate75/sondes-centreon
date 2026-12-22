#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kev.sh
# Description : Surveille le catalogue KEV de la CISA (failles réellement
#               exploitées par des attaquants) et signale les nouvelles qui
#               touchent les produits utilisés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_kev.sh [-u <valeur>] [-x <valeur>] [-f <valeur>]
#               [-E <valeur>] [-j <n>] [-R] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Des dizaines de milliers de failles sont publiées chaque année ; celles de ce
# catalogue sont exploitées en ce moment. Une entrée qui concerne un produit
# utilisé se traite dans la journée, pas au prochain cycle de mise à jour.
#
# Une fois la faille corrigée, l'acquitter ou ajouter son numéro à -E. Un
# contrôle par heure suffit.
#
# Contrôles :
#   - faille ajoutée depuis moins de -j jours sur un produit suivi → CRITICAL
#   - catalogue plus mis à jour depuis 30 jours → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Un parc Linux et Windows :
#   ./check_kev.sh -f 'Linux|Microsoft|Veeam|Fortinet'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_kev.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://www.cisa.gov"
relais=""
filtre=""
exclusion=""
jours=14
rancongiciel=0
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut https://www.cisa.gov)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -f  Expression régulière des éditeurs et produits utilisés, par exemple
      'Linux|Cisco|Veeam' (obligatoire)
  -E  Expression régulière des failles à ignorer : numéro CVE déjà traité, ou
      produit
  -j  Ancienneté maximale de l'ajout au catalogue, en jours (défaut 14)
  -R  Ne retenir que les failles utilisées par des rançongiciels
  -t  Délai maximum par requête en secondes (défaut 20)
AIDE
}

while getopts "u:x:f:E:j:Rt:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        R) rancongiciel=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in jours delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="Failles exploitées"
options_curl=(-L --compressed --max-redirs 3 -A "sonde-supervision")
[[ -n "$relais" ]] && options_curl+=(--proxy "$relais")
etat=$OK
problemes=(); critiques_vus=0
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Fonctions jq : date ISO en secondes, puis âge de cette date. jq 1.6 se décale d'une
# heure en été si le fuseau n'est pas UTC
export TZ=UTC
readonly DATES='def instant: (capture("^(?<j>[0-9]{4}-[0-9]{2}-[0-9]{2})([T ](?<h>[0-9]{2}:[0-9]{2})(?<s>:[0-9]{2})?([.][0-9]+)?)? ?(Z|UTC|(?<g>[+-])(?<o>[0-9]{2}):?(?<m>[0-9]{2}))?$") | ((.j + "T" + (.h // "00:00") + (.s // ":00") + "Z") | fromdateiso8601) - (if .g then ((.o | tonumber) * 3600 + (.m | tonumber) * 60) * (if .g == "+" then 1 else -1 end) else 0 end)); def age: (now - instant) | floor;'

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
        401|403|429) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), quota de la source épuisé ou accès fermé"; exit $UNKNOWN ;;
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

[[ -z "$filtre" ]] && { echo "UNKNOWN - Produits à suivre manquants (-f)"; exit $UNKNOWN; }
appel_json /sites/default/files/feeds/known_exploited_vulnerabilities.json catalogue
IFS="$SEP" read -r nombre age < <(jq -r "$DATES"'[(.vulnerabilities | length), (.dateReleased | age)] | map(tostring) | join("\u001f")' <<< "$catalogue")
wait $! || lecture_ratee
(( age > 2592000 )) && signaler $UNKNOWN "catalogue plus mis à jour depuis $(duree "$age")"
trouvees=0
while IFS="$SEP" read -r cve produit titre ajout; do
    [[ -z "$cve" ]] && continue
    grep -qiE -- "$filtre" <<< "$produit" || continue
    [[ -n "$exclusion" ]] && grep -qiE -- "$exclusion" <<< "${cve} ${produit}" && continue
    trouvees=$((trouvees + 1)); signaler $CRITICAL "${cve} ${titre} (ajoutée le ${ajout})"
done < <(jq -r --argjson jours "$jours" --argjson rancon "$rancongiciel" "$DATES"'.vulnerabilities | sort_by(.dateAdded) | reverse[] | select((.dateAdded | age) < ($jours * 86400) and ($rancon == 0 or .knownRansomwareCampaignUse == "Known")) | [.cveID, (.vendorProject + " " + .product), (.vulnerabilityName | .[0:110]), .dateAdded] | join("\u001f")' <<< "$catalogue")
wait $! || lecture_ratee
mesure failles_au_catalogue "$nombre"
mesure failles_recentes "$trouvees" "" "" 1
conclure "aucune faille exploitée ajoutée en ${jours} j sur les produits suivis (${nombre} au catalogue)"
