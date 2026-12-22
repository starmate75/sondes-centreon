#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_hetzner.sh
# Description : Surveille les serveurs d'un projet Hetzner Cloud : arrêtés,
#               trafic inclus bientôt dépassé, sans sauvegarde
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_hetzner.sh [-u <valeur>] [-x <valeur>] [-s <valeur>]
#               [-E <valeur>] [-w <n>] [-c <n>] [-B] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un serveur arrêté reste facturé. Au-delà du trafic inclus, chaque téraoctet
# est facturé en plus : un miroir public ou une sauvegarde mal placée se
# découvre sur la facture.
#
# Contrôles :
#   - serveur arrêté → CRITICAL ; état transitoire (démarrage, migration) :
#     compté
#   - trafic sortant du mois ≥ -w / -c (défaut 80 / 100 % du trafic inclus)
#   - avec -B, serveur sans sauvegarde automatique → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/hetzner_credentials.conf) :
# Jeton d'API du projet, en lecture seule :
#   HETZNER_JETON="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Avec contrôle des sauvegardes :
#   ./check_hetzner.sh -B -E '^test-'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_hetzner.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://api.hetzner.cloud"
relais=""
serveurs=""
exclusion=""
trafic_warning=80
trafic_critical=100
sauvegarde=0
fichier_creds="/etc/centreon/hetzner_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut
      https://api.hetzner.cloud)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -s  Expression régulière des serveurs suivis (défaut : tous)
  -E  Expression régulière des serveurs à ignorer
  -w  Part du trafic inclus consommée avant WARNING, en % (défaut 80)
  -c  Part du trafic inclus consommée avant CRITICAL, en % (défaut 100)
  -B  Signaler les serveurs sans sauvegarde automatique
  -C  Fichier d'identifiants (défaut /etc/centreon/hetzner_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

while getopts "u:x:s:E:w:c:BC:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        s) serveurs="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) trafic_warning="$OPTARG" ;;
        c) trafic_critical="$OPTARG" ;;
        B) sauvegarde=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in trafic_warning trafic_critical delai; do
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
[[ -n "${HETZNER_JETON:-}" ]] || { echo "UNKNOWN - HETZNER_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

base_url="${url%/}"
prefixe="Hetzner Cloud"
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

entete_curl "Authorization: Bearer ${HETZNER_JETON}"

page=1; total=0; transitoires=0; maximum=0
while [[ "$page" =~ ^[0-9]+$ ]]; do
    appel_json "/v1/servers?per_page=50&page=${page}" reponse
    while IFS="$SEP" read -r nom statut part protege; do
        [[ -z "$nom" ]] && continue
        [[ -n "$serveurs" && ! "$nom" =~ $serveurs ]] && continue
        [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
        total=$((total + 1))
        case $statut in
            running) ;;
            off|stopping|deleting|unknown) signaler $CRITICAL "${nom} à l'état ${statut}" ;;
            *) transitoires=$((transitoires + 1)) ;;
        esac
        (( part > maximum )) && maximum=$part
        comparer "$part" "$trafic_warning" "$trafic_critical" "${nom} : ${part} % du trafic inclus consommé"
        (( sauvegarde == 1 )) && [[ "$protege" == "false" ]] && signaler $WARNING "${nom} sans sauvegarde automatique"
    done < <(jq -r '.servers[] | [.name, .status, (if (.included_traffic // 0) > 0 then ((.outgoing_traffic // 0) * 100 / .included_traffic | floor) else 0 end), (.backup_window != null)] | map(tostring) | join("\u001f")' <<< "$reponse")
    wait $! || lecture_ratee
    page=$(jq -r '.meta.pagination.next_page // empty' <<< "$reponse")
done
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun serveur visible avec ce jeton"; exit $UNKNOWN; }
mesure serveurs "$total"
mesure trafic_maximal "$maximum" "%" "$trafic_warning" "$trafic_critical"
conclure "${total} serveur(s) en marche$( (( transitoires > 0 )) && echo " dont ${transitoires} en transition"), trafic au plus à ${maximum} % de l'inclus"
