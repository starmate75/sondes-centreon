#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_api_rest.sh
# Description : Interroge une API REST quelconque, extrait une valeur par chemin
#               jq et lui applique des seuils. Gère l'authentification Basic,
#               Bearer et par en-tête, le code HTTP attendu et le temps de réponse.
#               -F/-A lisent le secret dans un fichier d'identifiants
#               (VARIABLE=valeur) au lieu de la ligne de commande : il
#               n'apparaît ni dans la commande Centreon ni dans ps.
#               -r mesure un en-tête de réponse (quota restant d'une API,
#               ex. x-ratelimit-remaining-day) au lieu du corps.
# Date        : 2026-12-23
# Version     : 1.5
# Usage       : ./check_api_rest.sh -u <url> [-j <chemin_jq>] [-w <warn>] [-c <crit>]
#               [-e <valeur_attendue>] [-a <auth>] [-E <entete>] [-S <code_http>]
#               [-F <fichier> -A <spec>] [-r <en-tête>] [-m <methode>] [-d <donnees>] [-n <nom_metrique>] [-l <libelle>]
#               [-x <diviseur>] [-i] [-k] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')

url=""
chemin_jq=""
seuil_warning=""
seuil_critical=""
valeur_attendue=""
authentification=""
fichier_identifiants=""
entete_mesure=""
usage_identifiants=""
entetes=()
code_http_attendu="200"
methode="GET"
donnees=""
nom_metrique="valeur"
libelle=""
diviseur=""
inverser=0
ignorer_certificat=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -u <url> [options]

  -u  URL à interroger (obligatoire)
  -j  Chemin jq de la valeur à extraire (ex: '.data.usage')
  -w  Seuil warning
  -c  Seuil critical
  -e  Valeur attendue (comparaison de chaîne, CRITICAL si différente)
  -a  Authentification : basic:utilisateur:motdepasse | bearer:jeton
  -E  En-tête supplémentaire (répétable), ex: 'X-Api-Key: abc'
  -F  Fichier d'identifiants (lignes VARIABLE=valeur), lu sans être exécuté
  -A  Usage des variables de -F : entete:<En-tête>:<VAR> | bearer:<VAR>
      | token:<VAR> (Authorization: Token) | basic:<VAR_UTILISATEUR>:<VAR_MDP>
  -r  En-tête de réponse dont la valeur est mesurée (au lieu de -j)
  -S  Code(s) HTTP attendu(s), séparés par des virgules (défaut 200)
  -m  Méthode HTTP (défaut GET)
  -d  Corps de la requête (implique POST si -m non fourni)
  -n  Nom de la métrique perfdata (défaut valeur)
  -l  Libellé affiché dans la sortie
  -x  Diviseur appliqué à la valeur (ex: 1048576 pour des octets en Mo)
  -i  Inverser les seuils (alerte si la valeur est INFÉRIEURE au seuil)
  -k  Accepter un certificat non vérifiable
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

while getopts "u:j:w:c:e:a:E:F:A:r:S:m:d:n:l:x:t:ikh" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        j) chemin_jq="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        e) valeur_attendue="$OPTARG" ;;
        a) authentification="$OPTARG" ;;
        E) [[ -n "$OPTARG" ]] && entetes+=("$OPTARG") ;;
        F) fichier_identifiants="$OPTARG" ;;
        A) usage_identifiants="$OPTARG" ;;
        r) entete_mesure="$OPTARG" ;;
        S) code_http_attendu="${OPTARG:-200}" ;;
        m) methode="${OPTARG:-GET}" ;;
        d) donnees="$OPTARG" ;;
        n) nom_metrique="${OPTARG:-valeur}" ;;
        l) libelle="$OPTARG" ;;
        x) diviseur="$OPTARG" ;;
        t) delai="${OPTARG:-10}" ;;
        i) inverser=1 ;;
        k) ignorer_certificat=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$url" ]] && { echo "UNKNOWN - URL manquante (-u)"; exit $UNKNOWN; }
[[ -n "$chemin_jq" ]] && ! command -v jq >/dev/null 2>&1 && \
    { echo "UNKNOWN - jq est requis pour l'extraction (-j)"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="$nom_metrique"
[[ -n "$donnees" && "$methode" == "GET" ]] && methode="POST"

# Construction des arguments curl
# --compressed : certains CDN servent un corps gzip même sans Accept-Encoding
# (variante en cache, Vary incomplet) ; curl le décode dans tous les cas
arguments=(-s -S --compressed -w '%{http_code} %{time_total}' -X "$methode" --max-time "$delai")
[[ $ignorer_certificat -eq 1 ]] && arguments+=(-k)
[[ -n "$donnees" ]] && arguments+=(-d "$donnees" -H 'Content-Type: application/json')

# Options de curl portant un secret : lues par --config, absentes de la liste des processus
options_secretes=""
option_curl() {
    local valeur=${2//\\/\\\\}
    options_secretes+="$1 = \"${valeur//\"/\\\"}\""$'\n'
}

case "$authentification" in
    basic:*)  option_curl user "${authentification#basic:}" ;;
    bearer:*) option_curl header "Authorization: Bearer ${authentification#bearer:}" ;;
    "")       ;;
    *)        echo "UNKNOWN - Format d'authentification invalide (-a)"; exit $UNKNOWN ;;
esac

# Valeur d'une variable du fichier d'identifiants
lire_identifiant() {
    sed -n "s/^${1}=//p" "$fichier_identifiants" | head -1 | sed "s/^[\"']//; s/[\"']\$//"
}

if [[ -n "$fichier_identifiants" ]]; then
    [[ -r "$fichier_identifiants" ]] || { echo "UNKNOWN - Fichier d'identifiants illisible : ${fichier_identifiants}"; exit $UNKNOWN; }
    IFS=':' read -r mode p1 p2 <<< "$usage_identifiants"
    case "$mode" in
        entete) secret=$(lire_identifiant "$p2"); option_curl header "${p1}: ${secret}" ;;
        bearer) secret=$(lire_identifiant "$p1"); option_curl header "Authorization: Bearer ${secret}" ;;
        token)  secret=$(lire_identifiant "$p1"); option_curl header "Authorization: Token ${secret}" ;;
        basic)  secret=$(lire_identifiant "$p2"); option_curl user "$(lire_identifiant "$p1"):${secret}" ;;
        *)      echo "UNKNOWN - Usage des identifiants invalide (-A)"; exit $UNKNOWN ;;
    esac
    [[ -n "$secret" ]] || { echo "UNKNOWN - Variable absente ou vide dans ${fichier_identifiants} (-A ${usage_identifiants})"; exit $UNKNOWN; }
fi

for entete in "${entetes[@]}"; do
    option_curl header "$entete"
done

corps=$(mktemp) || { echo "UNKNOWN - Fichier temporaire impossible"; exit $UNKNOWN; }
reponse_entetes=$(mktemp) || { echo "UNKNOWN - Fichier temporaire impossible"; exit $UNKNOWN; }
erreur_curl=$(mktemp) || { echo "UNKNOWN - Fichier temporaire impossible"; exit $UNKNOWN; }
trap 'rm -f "$corps" "$reponse_entetes" "$erreur_curl"' EXIT
arguments+=(-D "$reponse_entetes")

metadonnees=$(curl "${arguments[@]}" --config <(printf '%s' "$options_secretes") -o "$corps" "$url" 2>"$erreur_curl")
code_curl=$?
if [[ $code_curl -ne 0 || -z "$metadonnees" ]]; then
    # Message de curl (-S) : distingue délai dépassé (28), DNS (6), refus (7), TLS (35, 60)…
    cause=$(head -1 "$erreur_curl" | sed 's/^curl: ([0-9]*) //' | cut -c1-120)
    echo "CRITICAL - ${libelle} : API injoignable (curl ${code_curl}${cause:+ : ${cause}}, délai ${delai}s) sur ${url}"
    exit $CRITICAL
fi

code_http=${metadonnees%% *}
temps_reponse=${metadonnees##* }

if [[ ",${code_http_attendu// /}," != *",${code_http},"* ]]; then
    echo "CRITICAL - ${libelle} : code HTTP ${code_http} (attendu ${code_http_attendu}) | 'temps_reponse'=${temps_reponse}s;;;0"
    exit $CRITICAL
fi

# Sans extraction demandée, la disponibilité et le temps de réponse suffisent
if [[ -z "$chemin_jq" && -z "$entete_mesure" ]]; then
    echo "OK - ${libelle} : HTTP ${code_http} en ${temps_reponse}s | 'temps_reponse'=${temps_reponse}s;;;0"
    exit $OK
fi

if [[ -n "$entete_mesure" ]]; then
    valeur=$(awk -v e="${entete_mesure,,}" -F': *' 'tolower($1) == e { v = $2 } END { gsub(/\r/, "", v); print v }' "$reponse_entetes")
    [[ -z "$valeur" ]] && { echo "UNKNOWN - ${libelle} : en-tête '${entete_mesure}' absent de la réponse (HTTP ${code_http})"; exit $UNKNOWN; }
else
    valeur=$(jq -r "$chemin_jq" < "$corps" 2>/dev/null)
    if [[ $? -ne 0 || -z "$valeur" || "$valeur" == "null" ]]; then
        echo "UNKNOWN - ${libelle} : chemin '${chemin_jq}' introuvable dans la réponse"
        exit $UNKNOWN
    fi
fi

# Comparaison de chaîne : prioritaire sur les seuils numériques
if [[ -n "$valeur_attendue" ]]; then
    if [[ "$valeur" == "$valeur_attendue" ]]; then
        echo "OK - ${libelle} : ${valeur} | 'temps_reponse'=${temps_reponse}s;;;0"
        exit $OK
    fi
    echo "CRITICAL - ${libelle} : ${valeur} (attendu ${valeur_attendue}) | 'temps_reponse'=${temps_reponse}s;;;0"
    exit $CRITICAL
fi

if ! [[ "$valeur" =~ ^-?[0-9]+([.][0-9]+)?$ ]]; then
    echo "UNKNOWN - ${libelle} : valeur non numérique '${valeur}' et aucune valeur attendue (-e) fournie"
    exit $UNKNOWN
fi

if [[ -n "$diviseur" ]]; then
    valeur=$(awk -v v="$valeur" -v d="$diviseur" 'BEGIN{ if (d==0) exit 1; printf "%.2f", v/d }') \
        || { echo "UNKNOWN - Diviseur invalide (-x)"; exit $UNKNOWN; }
fi

perfdata="'${nom_metrique}'=${valeur};${seuil_warning};${seuil_critical};0 'temps_reponse'=${temps_reponse}s;;;0"

# Compare une valeur à un seuil dans le sens demandé (dépassement ou passage en dessous)
depasse() {
    local v="$1" s="$2"
    [[ -z "$s" ]] && return 1
    awk -v v="$v" -v s="$s" -v inv="$inverser" \
        'BEGIN { exit !(inv ? (v <= s) : (v >= s)) }'
}

if depasse "$valeur" "$seuil_critical"; then
    echo "CRITICAL - ${libelle} : ${valeur} | ${perfdata}"
    exit $CRITICAL
elif depasse "$valeur" "$seuil_warning"; then
    echo "WARNING - ${libelle} : ${valeur} | ${perfdata}"
    exit $WARNING
fi

echo "OK - ${libelle} : ${valeur} | ${perfdata}"
exit $OK
