#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bazarr.sh
# Description : Surveille Bazarr : liaison avec Sonarr et Radarr, fournisseurs
#               de sous-titres écartés et sous-titres manquants
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_bazarr.sh <ip> [-p <n>] [-S] [-k] [-w <n>] [-c <n>]
#               [-E <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un fournisseur de sous-titres qui refuse trop de demandes est écarté pour
# plusieurs heures. Bazarr continue sans lui et les sous-titres n'arrivent
# plus, sans erreur visible.
#
# Contrôles :
#   - Injoignable → CRITICAL
#   - Liaison en direct coupée avec Sonarr ou Radarr, quand elle est configurée
#     → CRITICAL
#   - Fournisseur écarté → WARNING ; tous écartés → CRITICAL
#   - Alertes de santé de Bazarr → WARNING
#   - Sous-titres manquants, avec -w et -c
#
# Fichier d'identifiants (-C, défaut /etc/centreon/bazarr_credentials.conf) :
#   BAZARR_CLE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_bazarr.sh 192.0.2.10
#
#   Alerte de santé connue :
#   ./check_bazarr.sh 192.0.2.10 -E 'Host name checking'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bazarr.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=6767
https=0
insecure=0
manquants_warn=""
manquants_crit=""
exclusion=""
fichier_creds="/etc/centreon/bazarr_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Bazarr (premier argument)
  -p  Port (défaut 6767)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Sous-titres manquants, WARNING (défaut : seulement mesurés)
  -c  Sous-titres manquants, CRITICAL (défaut : aucun)
  -E  Expression régulière des fournisseurs et alertes de santé à ignorer
  -C  Fichier d'identifiants (défaut /etc/centreon/bazarr_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:E:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) manquants_warn="$OPTARG" ;;
        c) manquants_crit="$OPTARG" ;;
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
for nombre in port manquants_warn manquants_crit delai; do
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
[[ -n "${BAZARR_CLE:-}" ]] || { echo "UNKNOWN - BAZARR_CLE absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Bazarr ${hote}"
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

entete_curl "X-API-KEY: ${BAZARR_CLE}"

appel_json /api/system/status statut
version=$(jq -r '.data.bazarr_version // empty' <<< "$statut")
[[ -z "$version" ]] && lecture_ratee
appel_json /api/system/settings reglages
IFS="$SEP" read -r avec_sonarr avec_radarr < <(jq -r '[(.general.use_sonarr // false), (.general.use_radarr // false)] | map(tostring) | join("\u001f")' <<< "$reglages")
wait $! || lecture_ratee
appel_json /api/badges compteurs
IFS="$SEP" read -r episodes films sonarr radarr < <(jq -r '[(.episodes // 0), (.movies // 0), (.sonarr_signalr // ""), (.radarr_signalr // "")] | map(tostring) | join("\u001f")' <<< "$compteurs")
wait $! || lecture_ratee
[[ "$avec_sonarr" == "true" && "$sonarr" != "LIVE" ]] && signaler $CRITICAL "liaison avec Sonarr coupée"
[[ "$avec_radarr" == "true" && "$radarr" != "LIVE" ]] && signaler $CRITICAL "liaison avec Radarr coupée"
appel_json "/api/providers" fournisseurs
total=0; ecartes=0
while IFS="$SEP" read -r nom situation reprise; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    [[ "$situation" == "Good" ]] && continue
    ecartes=$((ecartes + 1))
    signaler $WARNING "fournisseur ${nom} écarté : ${situation}${reprise:+, reprise ${reprise}}"
done < <(jq -r '.data[]? | [.name, (.status // ""), (.retry // "" | if . == "-" then "" else . end)] | map(tostring) | join("\u001f")' <<< "$fournisseurs")
wait $! || lecture_ratee
(( total > 0 && ecartes == total )) && signaler $CRITICAL "tous les fournisseurs sont écartés"
appel_json /api/system/health sante
while IFS="$SEP" read -r objet detail; do
    [[ -z "$objet" ]] && continue
    [[ -n "$exclusion" && "${objet} ${detail}" =~ $exclusion ]] && continue
    signaler $WARNING "${objet} : ${detail:0:110}"
done < <(jq -r '.data[]? | [.object, .issue] | map(tostring | gsub("[\n\t]"; " ")) | join("\u001f")' <<< "$sante")
wait $! || lecture_ratee
manquants=$((episodes + films))
comparer "$manquants" "$manquants_warn" "$manquants_crit" "${manquants} sous-titres manquants"
mesure manquants_episodes "$episodes"
mesure manquants_films "$films"
mesure fournisseurs "$total"
mesure fournisseurs_ecartes "$ecartes"
conclure "version ${version}, ${total} fournisseur(s) actif(s), ${manquants} sous-titre(s) manquant(s)"
