#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nomad.sh
# Description : Supervise une grappe HashiCorp Nomad : meneur, santé des
#               serveurs, tolérance de panne et nœuds clients perdus ou retirés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_nomad.sh <ip> [-p <n>] [-S] [-k] [-n <n>] [-C <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand un nœud client disparaît, Nomad replace ses tâches ailleurs tant qu'il
# reste de la capacité : la perte passe inaperçue. Un nœud oublié en «
# ineligible » après une maintenance réduit de même la grappe sans rien casser.
#
# Contrôles :
#   - injoignable, ou aucun meneur élu → CRITICAL
#   - serveur en mauvaise santé → CRITICAL ; tolérance de panne sous -n
#     (facultatif) → WARNING
#   - nœud client « down » ou « disconnected » → CRITICAL
#   - nœud retiré de l'ordonnancement sans être en cours de vidage → WARNING
#   - aucun nœud client prêt → CRITICAL
#
# Fichier d'identifiants (-C, défaut /etc/centreon/nomad_credentials.conf ;
# facultatif) :
# Jeton ACL avec operator:read et node:read, si les ACL sont actives :
#   NOMAD_TOKEN="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_nomad.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_nomad.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=4646
https=0
insecure=0
tolerance=""
fichier_creds="/etc/centreon/nomad_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Nomad (premier argument)
  -p  Port (défaut 4646)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -n  Pannes de serveur tolérées au minimum (exemple : 1 pour une grappe de
      trois ; aucun contrôle par défaut)
  -C  Fichier d'identifiants (défaut /etc/centreon/nomad_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skn:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        n) tolerance="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port tolerance delai; do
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
prefixe="Nomad ${hote}"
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

[[ -n "${NOMAD_TOKEN:-}" ]] && entete_curl "X-Nomad-Token: ${NOMAD_TOKEN}"

appel "/v1/status/leader" meneur "500"
meneur=$(tr -d '"\n ' <<< "$meneur")
[[ "$code_http" != "200" || -z "$meneur" || "$meneur" == *"cluster"* ]] && { signaler $CRITICAL "aucun meneur élu"; conclure ""; }

# 429 : au moins un serveur en mauvaise santé
appel "/v1/operator/autopilot/health" autopilote "403 429 500"
marge=""; serveurs=""
if [[ "$code_http" == "200" || "$code_http" == "429" ]]; then
    IFS="$SEP" read -r marge serveurs < <(jq -r '[.FailureTolerance // 0, (.Servers | length)] | map(tostring) | join("\u001f")' <<< "$autopilote")
    while IFS="$SEP" read -r nom statut; do
        [[ -n "$nom" ]] && signaler $CRITICAL "serveur ${nom} en mauvaise santé (${statut})"
    done < <(jq -r '.Servers[]? | select(.Healthy != true) | [.Name, .SerfStatus] | join("\u001f")' <<< "$autopilote")
    [[ -n "$tolerance" ]] && (( marge < ${tolerance%.*} )) && signaler $WARNING "${marge} panne(s) de serveur tolérée(s), ${tolerance} attendue(s)"
fi

appel_json "/v1/nodes" noeuds
total=0; prets=0; perdus=0
while IFS="$SEP" read -r nom statut eligible vidage; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    case $statut in
        ready)
            if [[ "$eligible" == "eligible" ]]; then prets=$((prets + 1))
            elif [[ "$vidage" != "true" ]]; then signaler $WARNING "nœud ${nom} retiré de l'ordonnancement"; fi ;;
        initializing) ;;
        *) perdus=$((perdus + 1)); signaler $CRITICAL "nœud ${nom} ${statut}" ;;
    esac
done < <(jq -r '.[] | [.Name, .Status, .SchedulingEligibility, .Drain] | map(tostring) | join("\u001f")' <<< "$noeuds")
(( prets == 0 )) && signaler $CRITICAL "aucun nœud client prêt sur ${total}"
mesure noeuds_prets "$prets"
mesure noeuds_perdus "$perdus" "" "" 1
[[ -n "$marge" ]] && mesure tolerance_de_panne "$marge"
conclure "meneur ${meneur}, ${serveurs:-?} serveur(s) en bonne santé, ${prets}/${total} nœud(s) client(s) prêt(s)"
