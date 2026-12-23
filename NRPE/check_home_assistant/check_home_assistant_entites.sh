#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_home_assistant_entites.sh
# Description : Repère dans Home Assistant les entités indisponibles, les piles
#               faibles et les entités fantômes
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_home_assistant_entites.sh <ip> [-p <n>] [-S] [-k]
#               [-w <n>] [-c <n>] [-b <n>] [-B <n>] [-m <n>] [-i <valeur>]
#               [-E <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un détecteur de fumée ou de fuite dont la pile est vide reste affiché avec sa
# dernière valeur dans bien des tableaux de bord. Home Assistant sait pourtant
# qu'il ne répond plus.
#
# Contrôles :
#   - Entités indisponibles depuis plus de -m minutes
#   - Entités fantômes, laissées par une intégration retirée → comptées à part,
#     sans alerte
#   - Pile en pourcentage, ou capteur « pile faible » actif → selon -b et -B
#   - Aucune entité retenue → UNKNOWN
#
# Fichier d'identifiants (-C, défaut
# /etc/centreon/home_assistant_credentials.conf) :
#   HASS_JETON="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_home_assistant_entites.sh 192.0.2.10
#
#   Seulement les détecteurs :
#   ./check_home_assistant_entites.sh 192.0.2.10 -i '^binary_sensor\..*(fumee|fuite)'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_home_assistant_entites.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8123
https=0
insecure=0
absentes_warn=1
absentes_crit=""
pile_warn=20
pile_crit=5
minutes=15
inclusion=""
exclusion="^(button|scene|update)\."
fichier_creds="/etc/centreon/home_assistant_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Entités Home Assistant (premier argument)
  -p  Port (défaut 8123)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Entités indisponibles, WARNING (défaut 1)
  -c  Entités indisponibles, CRITICAL (défaut : aucun)
  -b  Pile en %, WARNING en dessous (défaut 20)
  -B  Pile en %, CRITICAL en dessous (défaut 5)
  -m  Durée d'indisponibilité tolérée en minutes (défaut 15)
  -i  Expression régulière des entités à contrôler, sur leur identifiant
      (toutes par défaut)
  -E  Expression régulière des entités à ignorer (défaut
      ^(button|scene|update)\.)
  -C  Fichier d'identifiants (défaut
      /etc/centreon/home_assistant_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:b:B:m:i:E:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) absentes_warn="$OPTARG" ;;
        c) absentes_crit="$OPTARG" ;;
        b) pile_warn="$OPTARG" ;;
        B) pile_crit="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
        i) inclusion="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port absentes_warn absentes_crit pile_warn pile_crit minutes delai; do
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
[[ -n "${HASS_JETON:-}" ]] || { echo "UNKNOWN - HASS_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Entités Home Assistant ${hote}"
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

# Fonction jq : âge d'une date ISO 8601, en secondes. jq 1.6 se décale d'une
# heure en été si le fuseau n'est pas UTC
export TZ=UTC
readonly DATES='def instant: (capture("^(?<j>[0-9]{4}-[0-9]{2}-[0-9]{2})([T ](?<h>[0-9]{2}:[0-9]{2})(?<s>:[0-9]{2})?([.][0-9]+)?)? ?(Z|UTC|(?<g>[+-])(?<o>[0-9]{2}):?(?<m>[0-9]{2}))?$") | ((.j + "T" + (.h // "00:00") + (.s // ":00") + "Z") | fromdateiso8601) - (if .g then ((.o | tonumber) * 3600 + (.m | tonumber) * 60) * (if .g == "+" then 1 else -1 end) else 0 end)); def age: (now - instant) | floor;'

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

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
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

entete_curl "Authorization: Bearer ${HASS_JETON}"

appel_json /api/states entites
total=0; absentes=0; fantomes=0; faibles=0; suivies=0; pire=100; listes=""
while IFS="$SEP" read -r identifiant nom nature valeur age; do
    [[ -z "$identifiant" ]] && continue
    [[ -n "$inclusion" && ! "$identifiant" =~ $inclusion ]] && continue
    [[ -n "$exclusion" && "$identifiant" =~ $exclusion ]] && continue
    total=$((total + 1))
    case $nature in
        fantome) fantomes=$((fantomes + 1)) ;;
        absente) (( age > ${minutes%.*} * 60 )) || continue
            absentes=$((absentes + 1)); (( absentes <= 5 )) && listes+=", ${nom}" ;;
        pile) suivies=$((suivies + 1))
            LC_ALL=C awk -v v="$valeur" -v p="$pire" 'BEGIN { exit !(v < p) }' && pire=$valeur
            avant=${#problemes[@]}
            comparer_bas "$valeur" "$pile_warn" "$pile_crit" "pile de ${nom} à ${valeur} %"
            (( ${#problemes[@]} > avant )) && faibles=$((faibles + 1)) ;;
        pile_faible) suivies=$((suivies + 1)); faibles=$((faibles + 1)); signaler $WARNING "pile de ${nom} faible" ;;
    esac
done < <(jq -r "$DATES"'if type != "array" then error("forme") else .[] end | .attributes as $a
    | (if .state == "unavailable" then (if $a.restored == true then "fantome" else "absente" end)
       elif $a.device_class == "battery" and (.state | test("^[0-9]+([.][0-9]+)?$")) then "pile"
       elif $a.device_class == "battery" and .state == "on" then "pile_faible" else "" end) as $n
    | [.entity_id, ($a.friendly_name // .entity_id), $n, .state, (.last_changed | age)] | map(tostring | gsub("[\n\t]"; " ")) | join("\u001f")' <<< "$entites")
wait $! || lecture_ratee
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune entité correspondante"; exit $UNKNOWN; }
problemes=("${problemes[@]% (seuil *}")
comparer "$absentes" "$absentes_warn" "$absentes_crit" "${absentes} entité(s) indisponible(s) : ${listes#, }"
mesure entites "$total"
mesure indisponibles "$absentes" "" "$absentes_warn" "$absentes_crit"
mesure fantomes "$fantomes"
mesure piles_faibles "$faibles"
(( suivies > 0 )) && mesure pile_la_plus_faible "$pire" %
conclure "${total} entité(s) suivies, toutes disponibles, ${suivies} pile(s) correcte(s)$( (( fantomes > 0 )) && echo ", ${fantomes} fantôme(s) à supprimer")"
