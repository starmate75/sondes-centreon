#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_intune_apns.sh
# Description : Prévient avant l'expiration du certificat Apple d'Intune (MDM
#               Push), et des jetons Apple d'enrôlement et d'achat en volume
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_intune_apns.sh <annuaire> [-u <valeur>] [-x <valeur>]
#               [-l <valeur>] [-w <n>] [-c <n>] [-V] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Ce certificat dure un an et se renouvelle avec le compte Apple qui l'a créé.
# S'il expire ou s'il est refait avec un autre compte, tous les iPhone, iPad et
# Mac doivent être enrôlés de nouveau, à la main.
#
# Autorisations d'application à accorder :
# DeviceManagementServiceConfig.Read.All, et DeviceManagementApps.Read.All pour
# les jetons VPP.
#
# Contrôles :
#   - certificat ou jeton expirant sous -w / -c jours (défaut 30 / 10) ; expiré
#     → CRITICAL
#   - compte Apple à utiliser pour le renouvellement rappelé dans la sortie
#
# Fichier d'identifiants (-C, défaut /etc/centreon/m365_credentials.conf) :
# Identifiant de l'application inscrite dans Entra ID :
#   M365_APPLICATION="00000000-0000-0000-0000-000000000000"
# Secret de cette application :
#   M365_SECRET="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_intune_apns.sh contoso.onmicrosoft.com
#
#   Certificat seul :
#   ./check_intune_apns.sh contoso.onmicrosoft.com -V
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_intune_apns.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://graph.microsoft.com"
relais=""
connexion="https://login.microsoftonline.com"
jours_warning=30
jours_critical=10
sans_vpp=0
fichier_creds="/etc/centreon/m365_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <annuaire> [options]

  <annuaire>  Annuaire Entra ID : domaine ou identifiant (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut
      https://graph.microsoft.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -l  Adresse de connexion Entra ID (défaut https://login.microsoftonline.com)
  -w  Jours restants avant WARNING (défaut 30)
  -c  Jours restants avant CRITICAL (défaut 10)
  -V  Ne pas contrôler les jetons d'achat en volume (VPP)
  -C  Fichier d'identifiants (défaut /etc/centreon/m365_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:l:w:c:VC:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        l) connexion="$OPTARG" ;;
        w) jours_warning="$OPTARG" ;;
        c) jours_critical="$OPTARG" ;;
        V) sans_vpp=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Annuaire Entra ID : domaine ou identifiant : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<annuaire> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in jours_warning jours_critical delai; do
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
for variable in M365_APPLICATION M365_SECRET; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="Certificat Apple Intune ${hote}"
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

# Obtient un jeton Microsoft Graph au nom de l'application ($1 : annuaire), puis
# l'ajoute aux en-têtes. Le secret ne passe que par la configuration curl
jeton_microsoft() {
    local reponse_jeton acces adresse_graph=$base_url secret=${M365_SECRET//\\/\\\\}
    base_url="${connexion%/}"
    printf 'data-urlencode = "client_secret=%s"\n' "${secret//\"/\\\"}" >> "$config_curl"
    appel_json "/$1/oauth2/v2.0/token" reponse_jeton "400 401" -d "client_id=${M365_APPLICATION}" -d grant_type=client_credentials --data-urlencode "scope=https://graph.microsoft.com/.default"
    : > "$config_curl"
    acces=$(jq -r '.access_token // empty' <<< "$reponse_jeton")
    if [[ -z "$acces" ]]; then
        echo "UNKNOWN - ${prefixe} : connexion refusée par Entra ID ($(jq -r '.error_description // .error // "sans motif"' <<< "$reponse_jeton" | tr '|\r\n' '/  ' | cut -c1-150))"
        exit $UNKNOWN
    fi
    base_url=$adresse_graph
    entete_curl "Authorization: Bearer ${acces}"
}

# Lit une collection Microsoft Graph, toutes pages réunies, dans la variable
# nommée $2 (une ligne JSON par élément)
lire_graph() {
    local route=$1 page tout=""
    while [[ -n "$route" ]]; do
        appel_json "$route" page
        jq -e '.value | type == "array"' <<< "$page" >/dev/null || lecture_ratee
        tout+="$(jq -c '.value[]' <<< "$page")"$'\n'
        route=$(jq -r '."@odata.nextLink" // empty' <<< "$page")
        [[ -z "$route" ]] && break
        # Le jeton ne part jamais vers une autre adresse que celle de Graph
        [[ "$route" == "$base_url"/* ]] || { echo "UNKNOWN - ${prefixe} : page suivante hors de ${base_url}"; exit $UNKNOWN; }
        route=${route#"$base_url"}
    done
    printf -v "$2" '%s' "$tout"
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

jeton_microsoft "$hote"
appel_json /v1.0/deviceManagement/applePushNotificationCertificate certificat 404
[[ "$code_http" == "404" ]] && { echo "UNKNOWN - ${prefixe} : aucun certificat Apple dans cet annuaire"; exit $UNKNOWN; }
IFS="$SEP" read -r compte reste < <(jq -r "$DATES"'[(.appleIdentifier // "?"), (if .expirationDateTime then (-(.expirationDateTime | age) / 86400 | floor) else "" end)] | map(tostring) | join("\u001f")' <<< "$certificat")
wait $! || lecture_ratee
[[ -z "$reste" ]] && lecture_ratee

# Compare les jours restants aux seuils ; $1 : libellé, $2 : jours, $3 : complément
echeance() {
    if (( $2 < 0 )); then signaler $CRITICAL "$1 expiré depuis $((-$2)) j$3"
    elif (( $2 < ${jours_critical%.*} )); then signaler $CRITICAL "$1 expirant dans $2 j$3"
    elif (( $2 < ${jours_warning%.*} )); then signaler $WARNING "$1 expirant dans $2 j$3"; fi
}
echeance "certificat Apple" "$reste" " (à renouveler avec le compte ${compte})"
perfdata+="'jours_restants_certificat'=${reste};${jours_warning}:;${jours_critical}: "
jetons=0
if (( sans_vpp == 0 )); then
    lire_graph /v1.0/deviceAppManagement/vppTokens vpp
    while IFS="$SEP" read -r nom statut jours_jeton; do
        [[ -z "$nom" ]] && continue
        jetons=$((jetons + 1))
        case $statut in valid|expired) ;; *) signaler $WARNING "jeton VPP ${nom} : ${statut}" ;; esac
        echeance "jeton VPP ${nom}" "$jours_jeton" ""
    done < <(jq -r "$DATES"'[(.organizationName // .appleId // "?"), (.state // "?"), (-(.expirationDateTime | age) / 86400 | floor)] | map(tostring) | join("\u001f")' <<< "$vpp")
    wait $! || lecture_ratee
fi
conclure "certificat Apple valable encore ${reste} j$( (( jetons > 0 )) && echo ", ${jetons} jeton(s) VPP valide(s)")"
