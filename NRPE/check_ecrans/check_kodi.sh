#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kodi.sh
# Description : Surveille une machine Kodi par JSON-RPC : application figée,
#               boîte de dialogue bloquante, médiathèque vidée et extensions
#               cassées
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_kodi.sh <ip> [-p <n>] [-S] [-k] [-f <n>] [-s <n>]
#               [-m <valeur>] [-E <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un nettoyage de médiathèque lancé pendant que le NAS est arrêté efface tous
# les films de Kodi. Leur nombre qui tombe est le seul indice, bien avant que
# quelqu'un s'installe devant l'écran.
#
# Dans Kodi : Paramètres > Services > Contrôle, autoriser le contrôle à
# distance par HTTP.
#
# Contrôles :
#   - Injoignable → CRITICAL ; compte refusé → UNKNOWN
#   - Boîte de dialogue d'erreur ou de confirmation ouverte → WARNING : plus
#     rien ne répond derrière elle
#   - Films ou séries sous les nombres donnés par -f et -s → CRITICAL
#   - Extension active mais cassée → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/kodi_credentials.conf ;
# facultatif) :
#   KODI_UTILISATEUR="kodi"
#   KODI_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_kodi.sh 192.0.2.10
#
#   Médiathèque de plus de 300 films et 40 séries :
#   ./check_kodi.sh 192.0.2.10 -f 300 -s 40
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_kodi.sh $HOSTADDRESS$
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
films_min=""
series_min=""
version_min=""
exclusion=""
fichier_creds="/etc/centreon/kodi_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Kodi (premier argument)
  -p  Port (défaut 8080)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -f  Films attendus au moins, CRITICAL en dessous (défaut : aucun contrôle)
  -s  Séries attendues au moins, CRITICAL en dessous (défaut : aucun contrôle)
  -m  Version minimale, WARNING en dessous
  -E  Expression régulière des extensions à ignorer
  -C  Fichier d'identifiants (défaut /etc/centreon/kodi_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skf:s:m:E:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        f) films_min="$OPTARG" ;;
        s) series_min="$OPTARG" ;;
        m) version_min="$OPTARG" ;;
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
for nombre in port films_min series_min delai; do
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
prefixe="Kodi ${hote}"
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

[[ -n "${KODI_UTILISATEUR:-}" ]] && compte_curl "$KODI_UTILISATEUR" "${KODI_MOT_DE_PASSE:-}"

# Toutes les questions partent en un seul lot
appel_json /jsonrpc reponses "" -H "Content-Type: application/json" --data '[
{"jsonrpc":"2.0","id":"version","method":"Application.GetProperties","params":{"properties":["version","name"]}},
{"jsonrpc":"2.0","id":"ecran","method":"GUI.GetProperties","params":{"properties":["currentwindow"]}},
{"jsonrpc":"2.0","id":"films","method":"VideoLibrary.GetMovies","params":{"limits":{"start":0,"end":1}}},
{"jsonrpc":"2.0","id":"series","method":"VideoLibrary.GetTVShows","params":{"limits":{"start":0,"end":1}}},
{"jsonrpc":"2.0","id":"lecture","method":"Player.GetActivePlayers"},
{"jsonrpc":"2.0","id":"extensions","method":"Addons.GetAddons","params":{"enabled":true,"properties":["name","broken"]}}]'
IFS="$SEP" read -r version numero fenetre titre films series lectures < <(jq -r '(map({key: (.id | tostring), value: .result}) | from_entries) as $r | $r.version.version as $v
    | [("\($v.major).\($v.minor)" + (if ($v.tag // "stable") != "stable" then " \($v.tag)" else "" end)), "\($v.major).\($v.minor)", ($r.ecran.currentwindow.id // 0), ($r.ecran.currentwindow.label // ""), ($r.films.limits.total // 0), ($r.series.limits.total // 0), ($r.lecture // [] | length)] | map(tostring) | join("\u001f")' <<< "$reponses")
wait $! || lecture_ratee
[[ "$numero" == "null.null" || -z "$numero" ]] && lecture_ratee
if [[ -n "$version_min" && "$numero" != "$version_min" && "$(printf '%s\n%s\n' "$numero" "$version_min" | sort -V | head -1)" == "$numero" ]]; then
    signaler $WARNING "version ${numero}, antérieure à ${version_min}"
fi
# Fenêtres modales de Kodi : confirmation, progression, choix, message
case $fenetre in
    10100|12002) signaler $WARNING "boîte de dialogue ouverte${titre:+ (${titre})}" ;;
esac
[[ -n "$films_min" ]] && (( films < ${films_min%.*} )) && signaler $CRITICAL "médiathèque réduite à ${films} film(s), ${films_min} attendus"
[[ -n "$series_min" ]] && (( series < ${series_min%.*} )) && signaler $CRITICAL "médiathèque réduite à ${series} série(s), ${series_min} attendues"
while IFS= read -r nom; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    signaler $WARNING "extension ${nom} cassée"
done < <(jq -r '.[] | select(.id == "extensions") | .result.addons[]? | select(.broken != null and .broken != false and .broken != "") | (.name // .addonid) | gsub("\\[/?[A-Z]+[^]]*\\]"; "")' <<< "$reponses")
wait $! || lecture_ratee
mesure films "$films"
mesure series "$series"
mesure lectures "$lectures"
conclure "version ${version}, ${films} film(s), ${series} série(s), $( (( lectures > 0 )) && echo "lecture en cours" || echo "au repos")"
