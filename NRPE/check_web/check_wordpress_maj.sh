#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_wordpress_maj.sh
# Description : Mises à jour en attente d'un site WordPress : version du cœur
#               (balise generator du flux RSS), des extensions et des thèmes
#               (API REST du site, mot de passe d'application d'un
#               administrateur), comparées aux dernières versions publiées sur
#               wordpress.org (api.wordpress.org). Une extension retirée du
#               répertoire wordpress.org n'est plus maintenue : WARNING, et
#               CRITICAL si le retrait est motivé par une faille de sécurité.
#               Les extensions absentes de wordpress.org (payantes, maison)
#               sont ignorées.
# Date        : 2026-12-23
# Version     : 1.3
# Usage       : ./check_wordpress_maj.sh [-f <fichier_conf>] [-c <nb>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuil par défaut (CRITICAL dès 5 mises à jour) :
#   ./check_wordpress_maj.sh
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Fichier /etc/centreon/wordpress_credentials.conf : WP_URL, WP_USER, WP_APP_PASS
#   Commande Centreon :
#   $USER1$/check_wordpress_maj.sh
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')
readonly API_WPORG="https://api.wordpress.org"

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    echo "Usage : $(basename "$0") [-f <fichier_conf>] [-c <nb>] [-t <timeout>]"
    echo ""
    echo "  -f  Fichier de configuration (défaut: /etc/centreon/wordpress_credentials.conf)"
    echo "      Variables : WP_URL (ex. https://exemple.fr), WP_USER, WP_APP_PASS"
    echo "  -c  Nombre de mises à jour en attente déclenchant le CRITICAL (défaut: 5)"
    echo "  -t  Timeout des appels HTTP en secondes (défaut: 15)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Cœur, extensions et thèmes à jour"
    echo "  1 = WARNING  Au moins une mise à jour en attente, ou extension retirée de wordpress.org"
    echo "  2 = CRITICAL -c mises à jour ou plus, ou extension retirée pour faille de sécurité"
    echo "  3 = UNKNOWN  Site ou wordpress.org injoignable, identifiants refusés"
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
fichier_conf="/etc/centreon/wordpress_credentials.conf"
seuil_critique=5
timeout_http=15

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "f:c:t:h" opt; do
    case $opt in
        f) fichier_conf="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
        t) timeout_http="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

# ── Vérifications ──────────────────────────────────────────────────────────
[[ "$seuil_critique" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Seuil -c non entier"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise mais absente"; exit $UNKNOWN; }
[[ -r "$fichier_conf" ]] || { echo "UNKNOWN - Fichier de configuration illisible : $fichier_conf"; exit $UNKNOWN; }
source "$fichier_conf"
[[ -z "${WP_URL:-}" || -z "${WP_USER:-}" || -z "${WP_APP_PASS:-}" ]] && { echo "UNKNOWN - WP_URL, WP_USER ou WP_APP_PASS absent de $fichier_conf"; exit $UNKNOWN; }

# Indique si la version $2 est plus récente que $1
plus_recente() {
    [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$2" ]]
}

# GET authentifié sur l'API REST du site ; sort en UNKNOWN sur erreur
api_site() {
    local reponse code
    reponse=$(curl -s --max-time "$timeout_http" -w '\n%{http_code}' --config <(option_curl user "${WP_USER}:${WP_APP_PASS}") "${WP_URL%/}/wp-json/$1" 2>/dev/null)
    code=$(tail -n1 <<< "$reponse")
    case "$code" in
        200) sed '$d' <<< "$reponse" ;;
        000) echo "UNKNOWN - Site ${WP_URL} injoignable" >&2; return 1 ;;
        401|403) echo "UNKNOWN - Identifiants WordPress refusés (HTTP ${code})" >&2; return 1 ;;
        *) echo "UNKNOWN - API REST WordPress : HTTP ${code} sur $1" >&2; return 1 ;;
    esac
}

json_extensions=$(api_site "wp/v2/plugins" 2>&1) || { echo "$json_extensions"; exit $UNKNOWN; }
json_themes=$(api_site "wp/v2/themes" 2>&1) || { echo "$json_themes"; exit $UNKNOWN; }

etat_final=$OK
details=""
nb_maj=0
signaler() {
    (( $1 > etat_final )) && etat_final=$1
    details+="$2 / "
}

# ── Cœur ───────────────────────────────────────────────────────────────────
version_coeur=$(curl -s --max-time "$timeout_http" "${WP_URL%/}/feed/" 2>/dev/null | grep -o '<generator>[^<]*' | grep -oE '\?v=[0-9.]+' | cut -c4-)
derniere_coeur=$(curl -s --max-time "$timeout_http" "${API_WPORG}/core/version-check/1.7/" 2>/dev/null | jq -r '.offers[0].version // empty' 2>/dev/null)
[[ -z "$derniere_coeur" ]] && { echo "UNKNOWN - api.wordpress.org injoignable"; exit $UNKNOWN; }
if [[ -n "$version_coeur" ]] && plus_recente "$version_coeur" "$derniere_coeur"; then
    (( nb_maj++ ))
    signaler 1 "WordPress ${version_coeur} → ${derniere_coeur}"
fi

# ── Extensions (identifiant wordpress.org = dossier de l'extension) ──────
nb_extensions=0
non_verifiees=""
while IFS=$'\x1f' read -r slug nom version; do
    [[ -z "$slug" ]] && continue
    (( nb_extensions++ ))
    # Centreon coupe la sonde à 60 s : au-delà de 45 s, le reste est signalé non vérifié
    (( SECONDS > 45 )) && { non_verifiees+="${slug} "; continue; }
    info=$(curl -s --max-time "$timeout_http" "${API_WPORG}/plugins/info/1.2/?action=plugin_information&request%5Bslug%5D=${slug}&request%5Bfields%5D%5Bsections%5D=0" 2>/dev/null)
    IFS=$'\x1f' read -r derniere fermee raison <<< "$(jq -r '[ (.version // ""), ((.closed == true or .error == "closed") | tostring), (.reason // "") ] | join("\u001f")' <<< "$info" 2>/dev/null)"
    if [[ "$fermee" == "true" ]]; then
        if [[ "$raison" == *security* ]]; then
            signaler 2 "extension ${nom} retirée de wordpress.org pour faille de sécurité"
        else
            signaler 1 "extension ${nom} retirée de wordpress.org${raison:+ (${raison})}"
        fi
    elif [[ -n "$derniere" ]] && plus_recente "$version" "$derniere"; then
        (( nb_maj++ ))
        signaler 1 "${nom} ${version} → ${derniere}"
    elif ! jq -e 'type == "object"' <<< "$info" >/dev/null 2>&1; then
        # Une extension hors catalogue rend un objet « Plugin not found. » ; ici, aucune réponse
        non_verifiees+="${slug} "
    fi
done < <(jq -r '.[] | [ (.plugin | split("/")[0]), .name, .version ] | join("\u001f")' <<< "$json_extensions")

# ── Thèmes ─────────────────────────────────────────────────────────────────
while IFS=$'\x1f' read -r slug version; do
    [[ -z "$slug" ]] && continue
    (( SECONDS > 50 )) && { non_verifiees+="${slug} "; continue; }
    derniere=$(curl -s --max-time "$timeout_http" "${API_WPORG}/themes/info/1.2/?action=theme_information&request%5Bslug%5D=${slug}" 2>/dev/null | jq -r '.version // empty' 2>/dev/null)
    if [[ -n "$derniere" ]] && plus_recente "$version" "$derniere"; then
        (( nb_maj++ ))
        signaler 1 "thème ${slug} ${version} → ${derniere}"
    fi
done < <(jq -r '.[] | [ .stylesheet, .version ] | join("\u001f")' <<< "$json_themes")

if (( etat_final == OK )) && [[ -z "$version_coeur" || -n "$non_verifiees" ]]; then
    [[ -z "$version_coeur" ]] && non_verifiees+="WordPress (version non publiée par ${WP_URL%/}/feed/) "
    echo "UNKNOWN - ${WP_URL} : version(s) non vérifiée(s) : $(cut -c1-200 <<< "${non_verifiees% }")"
    exit $UNKNOWN
fi
(( seuil_critique > 0 && nb_maj >= seuil_critique )) && etat_final=$CRITICAL
perfdata="'mises_a_jour'=${nb_maj};1;${seuil_critique};0 'extensions'=${nb_extensions};;;0"

case $etat_final in
    2) echo "CRITICAL - ${WP_URL} : ${nb_maj} mise(s) à jour en attente : ${details% / } | ${perfdata}" ;;
    1) echo "WARNING - ${WP_URL} : ${details% / } | ${perfdata}" ;;
    *) echo "OK - ${WP_URL} à jour : WordPress ${version_coeur:-?}, ${nb_extensions} extension(s), thème(s) | ${perfdata}" ;;
esac
exit $etat_final
