#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_pihole.sh
# Description : Supervise Pi-hole (version 6 et suivantes) : filtrage
#               désactivé, listes jamais rafraîchies, requêtes et alertes
#               internes
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_pihole.sh <ip> [-p <n>] [-S] [-k] [-j <n>] [-m <n>]
#               [-D] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quelqu'un a coupé le filtrage « pour cinq minutes », sans limite de durée. Ou
# les listes ne sont plus rafraîchies depuis le printemps. Dans les deux cas,
# la résolution marche, et personne ne remarque rien.
#
# Contrôles :
#   - résolveur arrêté ou interface muette → CRITICAL
#   - filtrage désactivé → WARNING, sauf avec -D
#   - listes de blocage plus vieilles que -j jours (défaut 10), ou vides →
#     WARNING
#   - moins de -m requêtes en 24 h (défaut 1) → WARNING : plus personne ne
#     l'utilise
#   - messages de diagnostic de Pi-hole → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/pihole_credentials.conf) :
# Settings, Web interface / API, Configure app password :
#   PIHOLE_MOT_DE_PASSE="<mot de passe d'application>"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_pihole.sh 192.0.2.10
#
#   Pi-hole en HTTPS, certificat interne :
#   ./check_pihole.sh 192.0.2.10 -S -p 443 -k
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_pihole.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=80
https=0
insecure=0
jours=10
minimum=1
sans_filtrage=0
fichier_creds="/etc/centreon/pihole_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Pi-hole (premier argument)
  -p  Port (défaut 80)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -j  Âge des listes de blocage avant WARNING, en jours (défaut 10)
  -m  Nombre minimal de requêtes en 24 h avant WARNING (défaut 1)
  -D  Ne pas signaler le filtrage désactivé
  -C  Fichier d'identifiants (défaut /etc/centreon/pihole_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skj:m:DC:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        j) jours="$OPTARG" ;;
        m) minimum="$OPTARG" ;;
        D) sans_filtrage=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port jours minimum delai; do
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
[[ -n "${PIHOLE_MOT_DE_PASSE:-}" ]] || { echo "UNKNOWN - PIHOLE_MOT_DE_PASSE absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Pi-hole ${hote}"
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

# Une session est ouverte puis refermée : Pi-hole n'en garde que seize à la fois
session=$(jq -n --arg p "$PIHOLE_MOT_DE_PASSE" '{password: $p}' | curl -s --max-time "$delai" "${options_curl[@]}" -H 'Content-Type: application/json' --data @- -w '\n%{http_code}' "${base_url}/api/auth" 2>/dev/null)
case ${session##*$'\n'} in
    200) ;;
    401) echo "UNKNOWN - ${prefixe} : mot de passe refusé"; exit $UNKNOWN ;;
    429) echo "UNKNOWN - ${prefixe} : trop de sessions ouvertes sur l'API"; exit $UNKNOWN ;;
    404) echo "UNKNOWN - ${prefixe} : pas d'API de Pi-hole 6 à cette adresse"; exit $UNKNOWN ;;
    000) echo "CRITICAL - ${prefixe} : interface injoignable"; exit $CRITICAL ;;
    *) echo "UNKNOWN - ${prefixe} : HTTP ${session##*$'\n'} à l'ouverture de session"; exit $UNKNOWN ;;
esac
jeton=$(jq -r '.session.sid // empty' <<< "${session%$'\n'*}" 2>/dev/null)
[[ -n "$jeton" ]] && entete_curl "X-FTL-SID: ${jeton}"
fermer() { [[ -n "$jeton" ]] && curl -s -o /dev/null --max-time 3 "${options_curl[@]}" -X DELETE "${base_url}/api/auth" 2>/dev/null; rm -f "$config_curl"; }
trap fermer EXIT

appel_json '/api/dns/blocking' filtrage
appel_json '/api/stats/summary' resume
appel_json '/api/info/messages' messages
appel_json '/api/info/version' versions
mode=$(jq -r '.blocking // "inconnu"' <<< "$filtrage"); minuterie=$(jq -r '.timer // 0 | floor' <<< "$filtrage")
IFS="$SEP" read -r requetes bloquees part domaines maj clients < <(jq -r '[.queries.total, .queries.blocked, (.queries.percent_blocked // 0 | . * 10 | round / 10), .gravity.domains_being_blocked, (.gravity.last_update // 0), .clients.active] | map(. // 0 | tostring) | join("\u001f")' <<< "$resume")
wait $! || lecture_ratee
[[ "$requetes" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - ${prefixe} : compteurs absents de la réponse"; exit $UNKNOWN; }
case $mode in
    enabled) ;;
    disabled) (( sans_filtrage == 1 )) || signaler $WARNING "filtrage désactivé$( (( minuterie > 0 )) && echo ", reprise dans $(duree "$minuterie")" || echo " sans limite de durée")" ;;
    *) signaler $CRITICAL "résolveur en état ${mode}" ;;
esac
age=$(( maj > 0 ? $(date +%s) - maj : 0 ))
(( domaines <= 0 )) && signaler $WARNING "aucun domaine dans les listes de blocage"
(( age > ${jours%.*} * 86400 )) && signaler $WARNING "listes rafraîchies il y a $(duree "$age") (seuil ${jours} j)"
(( requetes < ${minimum%.*} )) && signaler $WARNING "${requetes} requête(s) en 24 h, plus personne ne l'interroge"
alertes=$(jq -r '[.messages[]? | (.plain // .type // "message")] | unique | .[:3] | join(", ")' <<< "$messages")
[[ -n "$alertes" ]] && signaler $WARNING "diagnostic : ${alertes:0:200}"
mesure requetes "$requetes"
mesure requetes_bloquees "$bloquees"
mesure part_bloquee "$part" "%"
mesure domaines_bloques "$domaines"
mesure clients_actifs "$clients"
mesure age_des_listes "$age" "s" "$((${jours%.*} * 86400))"
conclure "version $(jq -r '.version.core.local.version // "?"' <<< "$versions"), ${requetes} requête(s) en 24 h dont ${part} % bloquées, ${clients} client(s), ${domaines} domaines filtrés, listes de $(duree "$age")"
