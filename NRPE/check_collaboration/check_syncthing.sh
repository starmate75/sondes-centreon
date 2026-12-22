#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_syncthing.sh
# Description : Supervise un nœud Syncthing : dossiers arrêtés ou en erreur,
#               fichiers à synchroniser et appareils disparus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_syncthing.sh <ip> [-p <n>] [-S] [-k] [-j <n>] [-J <n>]
#               [-x <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Syncthing met un dossier à l'arrêt dès qu'un doute apparaît : marqueur
# .stfolder absent, disque démonté, droits perdus. C'est une sage précaution,
# mais la copie que l'on croit à jour ne l'est plus, et seule l'interface web
# le dit.
#
# Contrôles :
#   - injoignable → CRITICAL
#   - dossier en erreur (arrêté par Syncthing) → CRITICAL, avec le motif
#   - fichiers impossibles à synchroniser → WARNING ; dossier en pause →
#     WARNING
#   - appareil absent depuis ≥ -j / -J jours (défaut 3 / 14) ; appareil jamais
#     vu → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/syncthing_credentials.conf)
# :
# Clé d'API, Actions > Configuration :
#   SYNCTHING_CLE="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_syncthing.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_syncthing.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8384
https=0
insecure=0
jours_warning=3
jours_critical=14
exclusion=""
fichier_creds="/etc/centreon/syncthing_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Syncthing (premier argument)
  -p  Port (défaut 8384)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -j  Absence d'un appareil avant WARNING, en jours (défaut 3)
  -J  Absence d'un appareil avant CRITICAL, en jours (défaut 14)
  -x  Expression régulière des dossiers et appareils à ignorer
  -C  Fichier d'identifiants (défaut /etc/centreon/syncthing_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skj:J:x:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        j) jours_warning="$OPTARG" ;;
        J) jours_critical="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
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
[[ -n "${SYNCTHING_CLE:-}" ]] || { echo "UNKNOWN - SYNCTHING_CLE absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Syncthing ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
perfdata=""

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

entete_curl "X-API-Key: ${SYNCTHING_CLE}"

appel_json "/rest/system/status" statut
identifiant=$(jq -r '.myID // empty' <<< "$statut")
[[ -z "$identifiant" ]] && { echo "UNKNOWN - ${prefixe} : la réponse n'est pas celle de Syncthing"; exit $UNKNOWN; }
appel_json "/rest/config" configuration
dossiers=0; restant_total=0
while IFS="$SEP" read -r numero nom pause; do
    [[ -z "$numero" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    dossiers=$((dossiers + 1))
    [[ "$pause" == "true" ]] && { signaler $WARNING "dossier ${nom} en pause"; continue; }
    appel_json "/rest/db/status?folder=$(jq -rn --arg v "$numero" '$v | @uri')" etat_dossier
    IFS="$SEP" read -r situation erreur echecs restant < <(jq -r '[.state // "?", (.error // "" | .[0:120] | gsub("\n"; " ")), .errors // .pullErrors // 0, .needTotalItems // 0] | map(tostring) | join("\u001f")' <<< "$etat_dossier")
    restant_total=$((restant_total + restant))
    if [[ "$situation" == "error" || -n "$erreur" ]]; then signaler $CRITICAL "dossier ${nom} arrêté : ${erreur:-motif absent}"
    elif (( echecs > 0 )); then signaler $WARNING "dossier ${nom} : ${echecs} fichier(s) impossible(s) à synchroniser"; fi
done < <(jq -r '.folders[]? | [.id, (if (.label // "") == "" then .id else .label end), .paused // false] | map(tostring) | join("\u001f")' <<< "$configuration")
appel_json "/rest/system/connections" connexions
appel_json "/rest/stats/device" vus
appareils=0; connectes=0; maintenant=$(date +%s)
while IFS="$SEP" read -r nom connecte vu; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    appareils=$((appareils + 1))
    [[ "$connecte" == "true" ]] && { connectes=$((connectes + 1)); continue; }
    if (( vu <= 0 )); then signaler $WARNING "appareil ${nom} jamais vu"; continue; fi
    absence=$((maintenant - vu))
    comparer "$((absence / 86400))" "$jours_warning" "$jours_critical" "appareil ${nom} absent depuis $(duree "$absence")"
# Les appareils en pause le sont volontairement ; lastSeen porte un décalage horaire variable
done < <(jq -r --arg moi "$identifiant" --slurpfile c <(printf '%s' "$connexions") --slurpfile v <(printf '%s' "$vus") '.devices[]? | select(.deviceID != $moi and .paused != true)
    | .deviceID as $d | ($v[0][$d].lastSeen // "1970-01-01T00:00:00Z") as $s
    | [(if (.name // "") == "" then $d[0:7] else .name end), ($c[0].connections[$d].connected // false),
       (($s[0:19] + "Z" | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) - (if ($s | test("[+-][0-9]{2}:[0-9]{2}$")) then (($s[-5:-3] | tonumber) * 3600 + ($s[-2:] | tonumber) * 60) * (if $s[-6:-5] == "-" then -1 else 1 end) else 0 end))]
    | map(tostring) | join("\u001f")' <<< "$configuration")
mesure dossiers "$dossiers"
mesure elements_a_synchroniser "$restant_total"
mesure appareils "$appareils"
mesure appareils_connectes "$connectes"
conclure "${dossiers} dossier(s) en ordre, ${restant_total} élément(s) à synchroniser, ${connectes} appareil(s) connecté(s) sur ${appareils}"
