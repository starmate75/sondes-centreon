#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_librenms.sh
# Description : Surveille un serveur LibreNMS par son API : équipements jamais
#               relevés à temps, équipements arrêtés, alertes ouvertes et
#               version
# Version     : 1.1
# Modif       : 1.1 : calcul du fuseau en trois lignes
# Usage       : ./check_librenms.sh <ip> [-p <n>] [-S] [-k] [-m <n>] [-w <n>]
#               [-c <n>] [-a <n>] [-z <valeur>] [-E <valeur>] [-C <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# LibreNMS relève chaque équipement toutes les cinq minutes. Quand la tâche
# planifiée s'arrête ou n'arrive plus au bout du parc, les graphes se trouent
# sans qu'aucune alerte ne parte : les alertes sont calculées par la même
# tâche.
#
# Contrôles :
#   - API injoignable → CRITICAL
#   - Équipements en marche sans relevé depuis plus de -m minutes, en part du
#     total : le collecteur est arrêté ou débordé
#   - Équipements arrêtés et alertes ouvertes : comptés, WARNING avec -a
#   - Équipements désactivés ou ignorés → hors du compte
#
# Fichier d'identifiants (-C, défaut /etc/centreon/librenms_credentials.conf) :
#   LIBRENMS_JETON="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_librenms.sh 192.0.2.10
#
#   Alerter dès un équipement arrêté :
#   ./check_librenms.sh 192.0.2.10 -a 1
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_librenms.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=80
https=0
insecure=0
minutes=15
retard_warn=5
retard_crit=25
arretes_warn=""
fuseau=""
exclusion=""
fichier_creds="/etc/centreon/librenms_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur LibreNMS (premier argument)
  -p  Port (défaut 80)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -m  Âge du dernier relevé d'un équipement en minutes, au-delà duquel il est
      en retard (défaut 15)
  -w  Équipements en retard en %, WARNING (défaut 5)
  -c  Équipements en retard en %, CRITICAL (défaut 25)
  -a  Équipements arrêtés, WARNING (défaut : seulement comptés)
  -z  Fuseau horaire du serveur LibreNMS (défaut : celui du poller), par
      exemple UTC
  -E  Expression régulière des équipements à ignorer, sur leur nom d'hôte
  -C  Fichier d'identifiants (défaut /etc/centreon/librenms_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skm:w:c:a:z:E:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        m) minutes="$OPTARG" ;;
        w) retard_warn="$OPTARG" ;;
        c) retard_crit="$OPTARG" ;;
        a) arretes_warn="$OPTARG" ;;
        z) fuseau="$OPTARG" ;;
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
for nombre in port minutes retard_warn retard_crit arretes_warn delai; do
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
[[ -n "${LIBRENMS_JETON:-}" ]] || { echo "UNKNOWN - LIBRENMS_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="LibreNMS ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Part de $1 dans $2, en pourcentage à une décimale
pourcent() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", (b > 0) ? a * 100 / b : 0 }'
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

entete_curl "X-Auth-Token: ${LIBRENMS_JETON}"

appel_json /api/v0/system systeme
appel_json /api/v0/devices equipements
appel_json "/api/v0/alerts?state=1" alertes "404"
version=$(jq -r '.system[0].local_ver // empty' <<< "$systeme")
[[ -z "$version" ]] && lecture_ratee
# last_polled est à l'heure du serveur, sans fuseau
decalage=$(if [[ -n "$fuseau" ]]; then TZ="$fuseau"; else unset TZ; fi; date +%z)
signe="${decalage:0:1}"
decalage=$(( 10#${decalage:1:2} * 3600 + 10#${decalage:3:2} * 60 ))
[[ "$signe" == "-" ]] && decalage=$(( -decalage ))
total=0; retard=0; arretes=0; jamais=0; pire=0; noms_retard=""; noms_arretes=""
while IFS="$SEP" read -r nom en_marche age; do
    [[ -z "$nom" ]] && continue
    if [[ "$age" != "jamais" ]] && (( age < -300 )); then
        echo "UNKNOWN - ${prefixe} : relevés datés dans le futur, fuseau du serveur à donner par -z"
        exit $UNKNOWN
    fi
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    if [[ "$en_marche" != "true" ]]; then
        arretes=$((arretes + 1)); (( arretes <= 5 )) && noms_arretes+=", ${nom}"
    elif [[ "$age" == "jamais" ]]; then
        jamais=$((jamais + 1)); retard=$((retard + 1)); (( retard <= 5 )) && noms_retard+=", ${nom} (jamais relevé)"
    elif (( age > ${minutes%.*} * 60 )); then
        retard=$((retard + 1)); (( age > pire )) && pire=$age
        (( retard <= 5 )) && noms_retard+=", ${nom} ($(duree "$age"))"
    fi
done < <(jq -r --argjson d "$decalage" "$DATES"'if (.devices | type) != "array" then error("forme") else . end
    | .devices[] | select((.disabled // 0 | tostring | test("^(0|false)$")) and (.ignore // 0 | tostring | test("^(0|false)$")))
    | [.hostname, (.status | tostring | test("^(1|true)$")), (if .last_polled then ((.last_polled | age) + $d) else "jamais" end)] | map(tostring) | join("\u001f")' <<< "$equipements")
wait $! || lecture_ratee
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun équipement actif visible avec ce jeton"; exit $UNKNOWN; }
ouvertes=$(jq -r '.alerts // [] | length' <<< "$alertes")
en_marche=$((total - arretes))
part=$(pourcent "$retard" "$en_marche")
comparer "$part" "$retard_warn" "$retard_crit" "${retard} équipement(s) sans relevé récent sur ${en_marche}${noms_retard:+ : ${noms_retard#, }}"
comparer "$arretes" "$arretes_warn" "" "${arretes} équipement(s) arrêté(s) : ${noms_arretes#, }"
mesure en_retard "$part" % "$retard_warn" "$retard_crit"
mesure equipements "$total"
mesure equipements_arretes "$arretes" "" "$arretes_warn"
mesure alertes_ouvertes "${ouvertes:-0}"
conclure "LibreNMS ${version}, ${total} équipement(s) dont ${arretes} arrêté(s), relevés à jour, ${ouvertes:-0} alerte(s) ouverte(s)"
