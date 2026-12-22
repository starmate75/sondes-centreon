#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_envoy.sh
# Description : Supervise un mandataire Envoy par son interface
#               d'administration : état, groupes sans serveur sain et
#               certificats
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_envoy.sh <ip> [-p <n>] [-S] [-k] [-m <n>] [-j <n>]
#               [-x <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Sous 50 % de serveurs sains, Envoy passe en mode panique : il envoie de
# nouveau du trafic à tous les serveurs, malades compris. Les erreurs se
# répandent au moment où l'on croit être protégé.
#
# Contrôles :
#   - injoignable, ou état autre que LIVE → CRITICAL (arrêt programmé :
#     WARNING)
#   - groupe à moins de -m % de serveurs sains (défaut 50) → CRITICAL
#   - serveur malade ou écarté dans un groupe → WARNING
#   - groupe sans aucun serveur → WARNING
#   - certificat à moins de -j jours (défaut 14) → WARNING ; expiré → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_envoy.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_envoy.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=9901
https=0
insecure=0
minimum=50
jours=14
exclusion=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Envoy (premier argument)
  -p  Port (défaut 9901)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -m  Part de serveurs sains d'un groupe avant CRITICAL, en % (défaut 50)
  -j  Jours restants d'un certificat avant WARNING (défaut 14)
  -x  Expression régulière des groupes à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skm:j:x:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        m) minimum="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port minimum jours delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Envoy ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
perfdata=""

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
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), authentification exigée"; exit $UNKNOWN ;;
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

appel_json "/server_info" serveur
IFS="$SEP" read -r statut version < <(jq -r '[.state // "?", (.version // "" | split("/")[1] // "?")] | join("\u001f")' <<< "$serveur")
case $statut in
    LIVE) ;;
    DRAINING) signaler $WARNING "arrêt en cours (DRAINING)" ;;
    *) signaler $CRITICAL "état ${statut}" ;;
esac
appel_json "/clusters?format=json" groupes
total=0; serveurs_total=0; malades_total=0
while IFS="$SEP" read -r nom serveurs malades fautifs; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); serveurs_total=$((serveurs_total + serveurs)); malades_total=$((malades_total + malades))
    if (( serveurs == 0 )); then signaler $WARNING "groupe ${nom} sans aucun serveur"; continue; fi
    (( malades == 0 )) && continue
    sains=$(( (serveurs - malades) * 100 / serveurs ))
    niveau=$WARNING
    (( sains < ${minimum%.*} || sains == 0 )) && niveau=$CRITICAL
    signaler "$niveau" "groupe ${nom} : ${malades} serveur(s) malade(s) sur ${serveurs} (${fautifs})"
done < <(jq -r '.cluster_statuses[]? | [.host_statuses[]?] as $h
    | [$h[] | select(.health_status as $s | ($s | keys_unsorted | any(startswith("failed_"))) or $s.eds_health_status == "UNHEALTHY" or $s.eds_health_status == "TIMEOUT")] as $m
    | [.name, ($h | length), ($m | length), ($m[:3] | map(.address.socket_address // {} | "\(.address):\(.port_value)") | join(", "))] | map(tostring) | join("\u001f")' <<< "$groupes")
appel_json "/certs" certificats
while IFS="$SEP" read -r chemin restant; do
    [[ -z "$chemin" ]] && continue
    if (( restant <= 0 )); then signaler $CRITICAL "certificat ${chemin} expiré"
    elif (( restant < ${jours%.*} )); then signaler $WARNING "certificat ${chemin} expire dans ${restant} j"; fi
done < <(jq -r '.certificates[]? | (.ca_cert[]?, .cert_chain[]?) | [(.path // .serial_number // "?"), (.days_until_expiration // "9999" | tostring)] | join("\u001f")' <<< "$certificats")
mesure groupes "$total"
mesure serveurs "$serveurs_total"
mesure serveurs_malades "$malades_total" "" 1
conclure "version ${version}, ${total} groupe(s), ${serveurs_total} serveur(s) sain(s)"
