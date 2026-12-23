#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_esphome.sh
# Description : Surveille les modules ESPHome par le tableau de bord : modules
#               hors ligne et micrologiciels en retard
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_esphome.sh <ip> [-p <n>] [-S] [-k] [-w <n>] [-c <n>]
#               [-r <n>] [-E <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Les modules ESPHome sont nombreux et muets : l'un d'eux peut rester débranché
# des semaines. Le tableau de bord les interroge tous et tient leur état à
# jour.
#
# Contrôles :
#   - Tableau de bord injoignable → CRITICAL
#   - Modules hors ligne, nommés
#   - Modules jamais installés, ou en sommeil profond → comptés, sans alerte
#   - Micrologiciel compilé avec une version d'ESPHome antérieure à celle du
#     tableau de bord
#   - Présence pas encore connue du tableau de bord → UNKNOWN si aucun module
#     n'a d'état
#
# Fichier d'identifiants (-C, défaut /etc/centreon/esphome_credentials.conf ;
# facultatif) :
#   ESPHOME_UTILISATEUR="supervision"
#   ESPHOME_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_esphome.sh 192.0.2.10
#
#   Alerter aussi sur les micrologiciels en retard :
#   ./check_esphome.sh 192.0.2.10 -r 1
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_esphome.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=6052
https=0
insecure=0
absents_warn=1
absents_crit=""
retard_warn=""
exclusion=""
fichier_creds="/etc/centreon/esphome_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur ESPHome (premier argument)
  -p  Port (défaut 6052)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Modules hors ligne, WARNING (défaut 1)
  -c  Modules hors ligne, CRITICAL (défaut : aucun)
  -r  Modules dont le micrologiciel est en retard, WARNING (défaut : seulement
      comptés)
  -E  Expression régulière des modules à ignorer
  -C  Fichier d'identifiants (défaut /etc/centreon/esphome_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:r:E:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) absents_warn="$OPTARG" ;;
        c) absents_crit="$OPTARG" ;;
        r) retard_warn="$OPTARG" ;;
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
for nombre in port absents_warn absents_crit retard_warn delai; do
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
prefixe="ESPHome ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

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

[[ -n "${ESPHOME_UTILISATEUR:-}" ]] && compte_curl "$ESPHOME_UTILISATEUR" "${ESPHOME_MOT_DE_PASSE:-}"

# Le tableau de bord n'interroge les modules que lorsqu'on le consulte : cette
# première lecture le réveille
appel_json /ping presence
appel_json /devices modules
appel_json /version version
version=$(jq -r '.version // empty' <<< "$version")
[[ -z "$version" ]] && lecture_ratee
total=0; absents=0; inconnus=0; dormeurs=0; retard=0; jamais=0; listes=""; noms_retard=""
while IFS="$SEP" read -r nom en_ligne installee courante sommeil; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    if [[ -z "$installee" ]]; then jamais=$((jamais + 1)); continue; fi
    # Un module en sommeil profond est absent la plupart du temps, c'est son régime normal
    [[ "$sommeil" == "true" ]] && en_ligne="dort"
    case $en_ligne in
        true) ;;
        dort) dormeurs=$((dormeurs + 1)) ;;
        false) absents=$((absents + 1)); (( absents <= 6 )) && listes+=", ${nom}" ;;
        *) inconnus=$((inconnus + 1)) ;;
    esac
    if [[ "$installee" != "$courante" ]]; then retard=$((retard + 1)); (( retard <= 4 )) && noms_retard+=", ${nom} (${installee})"; fi
done < <(jq -r --argjson p "$presence" '.configured | if type != "array" then error("forme") else .[] end | [(.friendly_name // .name), ($p[.configuration] | tostring), (.deployed_version // ""), (.current_version // ""), (.uses_deep_sleep // false)] | map(tostring) | join("\u001f")' <<< "$modules")
wait $! || lecture_ratee
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun module configuré"; exit $UNKNOWN; }
installes=$((total - jamais))
(( inconnus > 0 && inconnus == installes - dormeurs )) && signaler $UNKNOWN "présence des modules pas encore connue, à relire au prochain passage"
comparer "$absents" "$absents_warn" "$absents_crit" "${absents} module(s) hors ligne : ${listes#, }"
comparer "$retard" "$retard_warn" "" "${retard} micrologiciel(s) en retard : ${noms_retard#, }"
mesure modules "$total"
mesure modules_hors_ligne "$absents" "" "$absents_warn" "$absents_crit"
mesure micrologiciels_en_retard "$retard" "" "$retard_warn"
conclure "version ${version}, $((installes - absents - inconnus - dormeurs)) module(s) en ligne sur ${installes}$( (( dormeurs > 0 )) && echo " dont ${dormeurs} en sommeil profond"), ${retard} micrologiciel(s) en retard$( (( inconnus > 0 )) && echo ", ${inconnus} de présence inconnue")$( (( jamais > 0 )) && echo ", ${jamais} jamais installé(s)")"
