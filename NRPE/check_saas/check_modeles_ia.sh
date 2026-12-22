#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_modeles_ia.sh
# Description : Vérifie que les modèles d'intelligence artificielle appelés par
#               une application sont toujours proposés par leur fournisseur
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_modeles_ia.sh <fournisseur> [-x <valeur>] [-u <valeur>]
#               [-m <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Les fournisseurs retirent leurs anciens modèles à date fixe : du jour au
# lendemain, l'application qui l'appelle ne reçoit plus que des erreurs 404. La
# sonde vérifie aussi que la clé est toujours acceptée.
#
# Un seul fournisseur par service Centreon, avec son propre fichier
# d'identifiants (-C).
#
# Contrôles :
#   - modèle introuvable → CRITICAL ; annoncé en fin de vie (Mistral) → WARNING
#   - clé refusée → CRITICAL : l'application qui s'en sert est coupée elle
#     aussi
#
# Fichier d'identifiants (-C, défaut /etc/centreon/modeles_ia_credentials.conf)
# :
# Clé d'appel du fournisseur interrogé ; la lecture des modèles n'est pas
# facturée :
#   IA_CLE_API="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_modeles_ia.sh mistral -m mistral-small-latest
#
#   Deux modèles, un fichier de clé dédié :
#   ./check_modeles_ia.sh openai -m gpt-5,text-embedding-3-small -C /etc/centreon/openai_credentials.conf
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_modeles_ia.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
relais=""
url=""
modeles=""
fichier_creds="/etc/centreon/modeles_ia_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <fournisseur> [options]

  <fournisseur>  Fournisseur : openai, anthropic ou mistral (premier argument)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -u  Adresse de l'API, pour un relais interne ou un service compatible (défaut
      : celle du fournisseur)
  -m  Identifiants des modèles utilisés, séparés par des virgules (obligatoire)
  -C  Fichier d'identifiants (défaut /etc/centreon/modeles_ia_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "x:u:m:C:t:h" opt; do
    case $opt in
        x) relais="$OPTARG" ;;
        u) url="$OPTARG" ;;
        m) modeles="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Fournisseur : openai : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<fournisseur> doit être le premier argument)"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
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
[[ -n "${IA_CLE_API:-}" ]] || { echo "UNKNOWN - IA_CLE_API absent de ${fichier_creds}"; exit $UNKNOWN; }

prefixe="Modèles IA ${hote}"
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

[[ -z "$modeles" ]] && { echo "UNKNOWN - Modèles manquants (-m)"; exit $UNKNOWN; }
case $hote in
    openai) base_url=${url:-https://api.openai.com}; entete_curl "Authorization: Bearer ${IA_CLE_API}" ;;
    mistral) base_url=${url:-https://api.mistral.ai}; entete_curl "Authorization: Bearer ${IA_CLE_API}" ;;
    anthropic) base_url=${url:-https://api.anthropic.com}; entete_curl "x-api-key: ${IA_CLE_API}"; entete_curl "anthropic-version: 2023-06-01" ;;
    *) echo "UNKNOWN - Fournisseur inconnu : ${hote} (openai, anthropic ou mistral)"; exit $UNKNOWN ;;
esac
base_url=${base_url%/}
IFS=',' read -r -a liste <<< "${modeles// /}"
total=0
for modele in "${liste[@]}"; do
    [[ "$modele" =~ ^[A-Za-z0-9._:/-]+$ ]] || { echo "UNKNOWN - Modèle invalide : ${modele}"; exit $UNKNOWN; }
    appel "/v1/models/${modele}" reponse "401 403 404"
    case $code_http in
        401|403) signaler $CRITICAL "clé refusée par ${hote} (HTTP ${code_http})"; break ;;
        404) signaler $CRITICAL "modèle ${modele} retiré ou inconnu" ;;
        *)
            jq -e '.id' <<< "$reponse" >/dev/null 2>&1 || lecture_ratee
            total=$((total + 1))
            fin=$(jq -r '.deprecation // empty' <<< "$reponse")
            [[ -n "$fin" ]] && signaler $WARNING "modèle ${modele} en fin de vie le $(date -d "$fin" +%d/%m/%Y 2>/dev/null || echo "$fin")" ;;
    esac
done
mesure modeles_disponibles "$total"
conclure "${total} modèle(s) disponible(s)"
