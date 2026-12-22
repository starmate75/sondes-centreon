#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_tailscale.sh
# Description : Surveille les machines d'un réseau Tailscale : absentes, clé
#               bientôt expirée, en attente d'approbation
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_tailscale.sh [-u <valeur>] [-x <valeur>] [-r <valeur>]
#               [-n <valeur>] [-m <n>] [-w <n>] [-c <n>] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La clé d'une machine expire par défaut au bout de six mois : le serveur
# distant disparaît du réseau, et il faut s'y rendre pour le reconnecter.
# Désactiver l'expiration sur les serveurs, ou surveiller l'échéance.
#
# Les postes et les téléphones s'éteignent normalement : ne désigner par -n que
# les serveurs.
#
# Contrôles :
#   - machine de -n absente depuis plus de -m minutes (défaut 15) → CRITICAL
#   - clé expirant sous -w / -c jours (défaut 14 / 3) ; déjà expirée depuis
#     moins de 30 jours → CRITICAL
#   - machine en attente d'approbation → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/tailscale_credentials.conf)
# :
# Jeton d'accès ; il expire au plus tard après 90 jours :
#   TAILSCALE_JETON="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveurs et routeurs :
#   ./check_tailscale.sh -n '^(srv|rtr)-' -m 5
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_tailscale.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://api.tailscale.com"
relais=""
reseau="-"
nom=""
minutes=15
cle_warning=14
cle_critical=3
fichier_creds="/etc/centreon/tailscale_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut
      https://api.tailscale.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -r  Nom du réseau (tailnet) ; « - » désigne celui du jeton (défaut)
  -n  Expression régulière des machines qui doivent être présentes (défaut :
      absences non signalées)
  -m  Absence tolérée pour les machines de -n, en minutes (défaut 15)
  -w  Jours avant l'expiration d'une clé pour WARNING (défaut 14)
  -c  Jours avant l'expiration d'une clé pour CRITICAL (défaut 3)
  -C  Fichier d'identifiants (défaut /etc/centreon/tailscale_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

while getopts "u:x:r:n:m:w:c:C:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        r) reseau="$OPTARG" ;;
        n) nom="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
        w) cle_warning="$OPTARG" ;;
        c) cle_critical="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in minutes cle_warning cle_critical delai; do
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
[[ -n "${TAILSCALE_JETON:-}" ]] || { echo "UNKNOWN - TAILSCALE_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

base_url="${url%/}"
prefixe="Tailscale"
options_curl=(-L --compressed --max-redirs 3 -A "sonde-supervision")
[[ -n "$relais" ]] && options_curl+=(--proxy "$relais")
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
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
        401|403|429) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), identifiants ou quota à vérifier"; exit $UNKNOWN ;;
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

entete_curl "Authorization: Bearer ${TAILSCALE_JETON}"

[[ "$reseau" =~ ^[A-Za-z0-9@._-]+$ ]] || { echo "UNKNOWN - Réseau invalide : ${reseau}"; exit $UNKNOWN; }
appel_json "/api/v2/tailnet/${reseau}/devices" reponse
total=0; presentes=0; attendues=0
while IFS="$SEP" read -r machine vue cle approuvee; do
    [[ -z "$machine" ]] && continue
    total=$((total + 1))
    (( vue < ${minutes%.*} * 60 )) && presentes=$((presentes + 1))
    if [[ -n "$nom" && "$machine" =~ $nom ]]; then
        attendues=$((attendues + 1))
        (( vue >= ${minutes%.*} * 60 )) && signaler $CRITICAL "${machine} absente depuis $(duree "$vue")"
    fi
    [[ "$approuvee" == "false" ]] && signaler $WARNING "${machine} en attente d'approbation"
    [[ -z "$cle" ]] && continue
    if (( cle < 0 )); then (( cle > -30 )) && signaler $CRITICAL "${machine} : clé expirée depuis $((-cle)) j"
    elif (( cle < ${cle_critical%.*} )); then signaler $CRITICAL "${machine} : clé expirant dans ${cle} j"
    elif (( cle < ${cle_warning%.*} )); then signaler $WARNING "${machine} : clé expirant dans ${cle} j"; fi
done < <(jq -r "$DATES"'.devices[] | [(.name // .hostname | split(".")[0]), (if .connectedToControl == true then 0 elif .lastSeen then (.lastSeen | age) else 0 end), (if .keyExpiryDisabled == true or (.expires // "") == "" or (.expires | startswith("0001")) then "" else (-(.expires | age) / 86400 | floor) end), (.authorized != false)] | map(tostring) | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune machine visible avec ce jeton"; exit $UNKNOWN; }
[[ -n "$nom" ]] && (( attendues == 0 )) && signaler $CRITICAL "aucune machine ne correspond à ${nom}"
mesure machines "$total"
mesure machines_presentes "$presentes"
conclure "${presentes} machine(s) présente(s) sur ${total}, clés valides"
