#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_harbor.sh
# Description : Supervise un registre Harbor : santé de chaque composant,
#               espace du stockage et registres distants reliés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_harbor.sh <ip> [-p <n>] [-H] [-k] [-w <n>] [-c <n>]
#               [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'état des composants se lit sans compte ; avec un administrateur, la sonde
# ajoute l'espace libre et l'état des registres distants, dont dépendent
# réplications et caches (proxy cache). Pour les quotas des projets et la
# fraîcheur des images, voir check_registry.sh.
#
# Contrôles :
#   - injoignable, ou composant en échec → CRITICAL
#   - occupation du stockage ≥ -w / -c % (défaut 80 / 90)
#   - registre distant injoignable → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/harbor_credentials.conf ;
# facultatif) :
# Compte administrateur, pour l'espace et les registres distants :
#   HARBOR_USER="..."
#   HARBOR_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_harbor.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_harbor.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=443
https=1
insecure=0
disque_warning=80
disque_critical=90
fichier_creds="/etc/centreon/harbor_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Harbor (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -w  Occupation du stockage avant WARNING, en % (défaut 80)
  -c  Occupation du stockage avant CRITICAL, en % (défaut 90)
  -C  Fichier d'identifiants (défaut /etc/centreon/harbor_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkw:c:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        w) disque_warning="$OPTARG" ;;
        c) disque_critical="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port disque_warning disque_critical delai; do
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
prefixe="Harbor ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
perfdata=""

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

[[ -n "${HARBOR_USER:-}" ]] && compte_curl "$HARBOR_USER" "${HARBOR_PASS:-}"

appel_json "/api/v2.0/health" sante
total=$(jq '.components | length' <<< "$sante")
[[ "$total" == "0" ]] && { echo "UNKNOWN - ${prefixe} : liste des composants absente"; exit $UNKNOWN; }
while IFS="$SEP" read -r nom erreur; do
    [[ -n "$nom" ]] && signaler $CRITICAL "composant ${nom} en échec${erreur:+ : ${erreur}}"
done < <(jq -r '.components[] | select(.status != "healthy") | [.name, (.error // "" | .[0:120] | gsub("\n"; " "))] | join("\u001f")' <<< "$sante")
mesure composants "$total"
texte=""
if [[ -n "${HARBOR_USER:-}" ]]; then
    appel_json "/api/v2.0/systeminfo/volumes" volumes
    # « total: 0 » : stockage objet, dont Harbor ne connaît pas la taille
    taux=$(jq -r '[.storage[]? | select(.total > 0) | (.total - .free) * 100 / .total] | max // empty | floor' <<< "$volumes")
    if [[ -n "$taux" ]]; then
        comparer "$taux" "$disque_warning" "$disque_critical" "stockage occupé à ${taux} %"
        mesure stockage "$taux" % "$disque_warning" "$disque_critical"
        texte=", stockage occupé à ${taux} %"
    fi
    appel_json "/api/v2.0/registries?page_size=100" registres
    while IFS="$SEP" read -r nom statut; do
        [[ -n "$nom" ]] && signaler $WARNING "registre distant ${nom} injoignable (${statut})"
    done < <(jq -r '.[]? | select(.status != "healthy" and (.status // "") != "") | [.name, .status] | join("\u001f")' <<< "$registres")
    texte+=", $(jq 'length' <<< "$registres") registre(s) distant(s)"
fi
conclure "${total} composant(s) en bonne santé${texte}"
