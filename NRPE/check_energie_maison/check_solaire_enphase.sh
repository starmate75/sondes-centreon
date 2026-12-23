#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_solaire_enphase.sh
# Description : Surveille une installation solaire Enphase par sa passerelle
#               locale : production nulle en plein jour, micro-onduleurs muets
#               ou à la traîne
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_solaire_enphase.sh <ip> [-p <n>] [-H] [-k]
#               [-a <valeur>] [-o <valeur>] [-e <n>] [-m <n>] [-f <n>] [-j <n>]
#               [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un micro-onduleur mort sur vingt retire cinq pour cent de production :
# personne ne le voit sur la facture. La sonde les compare entre eux, et
# seulement quand le soleil est assez haut pour que l'écart ait un sens.
#
# Le jeton de la passerelle s'obtient sur entrez.enphaseenergy.com, il vaut un
# an pour un propriétaire. Son certificat est signé par elle-même : « -k » est
# nécessaire.
#
# Contrôles :
#   - Passerelle injoignable → CRITICAL
#   - Soleil assez haut et production nulle → CRITICAL
#   - Micro-onduleur muet en plein jour → WARNING
#   - Micro-onduleur loin sous la médiane des autres → WARNING, au-dessus de 50
#     W de médiane
#   - Jeton bientôt expiré → WARNING
#   - Soleil trop bas → aucun contrôle de production, et la sortie le dit
#
# Fichier d'identifiants (-C, défaut /etc/centreon/enphase_credentials.conf) :
#   ENPHASE_JETON="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_solaire_enphase.sh 192.0.2.10
#
#   Panneaux près de Lille :
#   ./check_solaire_enphase.sh 192.0.2.10 -k -a 50.6 -o 3.1
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_solaire_enphase.sh $HOSTADDRESS$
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
latitude="46.6"
longitude="2.5"
elevation=15
minutes=60
faible=40
jeton_seuil=30
fichier_creds="/etc/centreon/enphase_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Solaire Enphase (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -a  Latitude des panneaux en degrés (défaut 46.6, centre de la France)
  -o  Longitude des panneaux en degrés, positive à l'est (défaut 2.5)
  -e  Hauteur du soleil en degrés à partir de laquelle on doit produire (défaut
      15)
  -m  Silence d'un micro-onduleur en minutes, en plein jour (défaut 60)
  -f  Production d'un micro-onduleur en % de la médiane, WARNING en dessous
      (défaut 40)
  -j  Jours restants du jeton, WARNING (défaut 30)
  -C  Fichier d'identifiants (défaut /etc/centreon/enphase_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hka:o:e:m:f:j:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        a) latitude="$OPTARG" ;;
        o) longitude="$OPTARG" ;;
        e) elevation="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
        f) faible="$OPTARG" ;;
        j) jeton_seuil="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port elevation minutes faible jeton_seuil delai; do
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
[[ -n "${ENPHASE_JETON:-}" ]] || { echo "UNKNOWN - ENPHASE_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Solaire Enphase ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Comme comparer, pour une valeur dont la baisse est à signaler
comparer_bas() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 <= c + 0) ? 2 : (w != "" && v + 0 <= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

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
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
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

entete_curl "Authorization: Bearer ${ENPHASE_JETON}"

for nombre in "$latitude" "$longitude"; do
    [[ "$nombre" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || { echo "UNKNOWN - Coordonnée invalide : ${nombre}"; exit $UNKNOWN; }
done
# Fin de validité du jeton, écrite dans sa partie centrale
charge=$(cut -d. -f2 <<< "$ENPHASE_JETON" | tr '_-' '/+')
while (( ${#charge} % 4 )); do charge+="="; done
expiration=$(base64 -d <<< "$charge" 2>/dev/null | jq -r '.exp // empty' 2>/dev/null)
if [[ "$expiration" =~ ^[0-9]+$ ]]; then
    reste=$(( (expiration - $(date +%s)) / 86400 ))
    (( expiration < $(date +%s) )) && { echo "UNKNOWN - ${prefixe} : jeton expiré, à renouveler sur entrez.enphaseenergy.com"; exit $UNKNOWN; }
    comparer_bas "$reste" "$jeton_seuil" "" "jeton expirant dans ${reste} j"
fi
appel_json /production.json production
IFS="$SEP" read -r puissance actifs < <(jq -r '(.production // error("forme")) as $p | ([$p[] | select(.type == "eim" and (.activeCount // 0) > 0)] | first) as $compteur | ([$p[] | select(.type == "inverters")] | first) as $onduleurs
    | [(($compteur // $onduleurs).wNow // 0 | round), ($onduleurs.activeCount // 0)] | map(tostring) | join("\u001f")' <<< "$production")
wait $! || lecture_ratee
[[ "$puissance" =~ ^-?[0-9]+$ ]] || lecture_ratee
appel_json /api/v1/production/inverters onduleurs
# Position du soleil, au demi-degré près : largement assez pour dire s'il fait jour
hauteur=$(LC_ALL=C awk -v t="$(date +%s)" -v lat="$latitude" -v lon="$longitude" 'BEGIN {
    r = atan2(0, -1) / 180; d = (t - 946728000) / 86400
    g = (357.529 + 0.98560028 * d) * r; l = (280.459 + 0.98564736 * d + 1.915 * sin(g) + 0.020 * sin(2 * g)) * r; e = 23.439 * r
    ad = atan2(cos(e) * sin(l), cos(l)); sd = sin(e) * sin(l); cd = sqrt(1 - sd * sd)
    h = (18.697374558 + 24.06570982441908 * d) * 15 * r + lon * r - ad
    s = sin(lat * r) * sd + cos(lat * r) * cd * cos(h); printf "%.1f", atan2(s, sqrt(1 - s * s)) / r }')
jour=0
LC_ALL=C awk -v h="$hauteur" -v e="$elevation" 'BEGIN { exit !(h >= e) }' && jour=1
IFS="$SEP" read -r total mediane muets noms_muets traines noms_traines < <(jq -r --argjson m "$((${minutes%.*} * 60))" --argjson f "${faible:-0}" '
    if type != "array" then error("forme") else . end | map({n: .serialNumber, w: (.lastReportWatts // 0), a: (now - (.lastReportDate // 0))}) as $o
    | ($o | map(select(.a <= $m) | .w) | sort | if length == 0 then 0 else .[length / 2 | floor] end) as $med
    | ($o | map(select(.a > $m))) as $x | ($o | map(select(.a <= $m and $med >= 50 and .w < $med * $f / 100))) as $y
    | [($o | length), $med, ($x | length), ($x[0:4] | map(.n) | join(", ")), ($y | length), ($y[0:4] | map("\(.n) (\(.w) W)") | join(", "))] | map(tostring) | join("\u001f")' <<< "$onduleurs")
wait $! || lecture_ratee
if (( jour == 1 )); then
    (( puissance <= 0 )) && signaler $CRITICAL "production nulle, soleil à ${hauteur%.*}° de hauteur"
    (( muets > 0 )) && signaler $WARNING "${muets} micro-onduleur(s) muet(s) sur ${total} : ${noms_muets}"
    (( traines > 0 )) && signaler $WARNING "${traines} micro-onduleur(s) à la traîne, médiane ${mediane} W : ${noms_traines}"
    contexte="soleil à ${hauteur%.*}°"
else contexte="soleil trop bas pour juger la production"; fi
(( puissance < 0 )) && puissance=0
mesure production "$puissance" W
mesure micro_onduleurs "$total"
mesure micro_onduleurs_muets "$( (( jour == 1 )) && echo "$muets" || echo 0)"
conclure "${puissance} W produits, ${total} micro-onduleur(s), ${contexte}"
