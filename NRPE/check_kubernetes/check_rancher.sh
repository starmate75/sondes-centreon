#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rancher.sh
# Description : Supervise les clusters gérés par un serveur Rancher : cluster
#               déconnecté ou en erreur, nœuds hors service, import jamais
#               terminé
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_rancher.sh <ip> [-p <n>] [-H] [-k] [-E <valeur>]
#               [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand l'agent d'un cluster perd le contact avec Rancher, le cluster continue
# de tourner mais n'est plus ni administré ni sauvegardé depuis la console.
# Rancher ne prévient pas de lui-même.
#
# Contrôles :
#   - cluster en attente ou en création depuis plus de deux heures → WARNING ;
#     autre transition : citée dans la sortie
#   - cluster en erreur ou indisponible → CRITICAL, avec le message de Rancher
#   - nœud ni actif ni volontairement isolé → WARNING
#   - serveur injoignable → CRITICAL ; jeton refusé → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/rancher_credentials.conf) :
# Jeton d'API d'un compte en lecture seule sur les clusters :
#   RANCHER_JETON="token-xxxxxx:cle"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_rancher.sh 192.0.2.10
#
#   Certificat interne, un cluster de test ignoré :
#   ./check_rancher.sh 192.0.2.10 -k -E '^essai'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_rancher.sh $HOSTADDRESS$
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
exclusion=""
fichier_creds="/etc/centreon/rancher_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Rancher (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -E  Expression régulière des clusters à ignorer
  -C  Fichier d'identifiants (défaut /etc/centreon/rancher_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:HkE:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        E) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port delai; do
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
[[ -n "${RANCHER_JETON:-}" ]] || { echo "UNKNOWN - RANCHER_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Rancher ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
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

entete_curl "Authorization: Bearer ${RANCHER_JETON}"

appel_json '/v3/clusters?limit=-1' clusters
appel_json '/v3/nodes?limit=-1' noeuds
total=0; actifs=0; transitions=0; nombre_noeuds=0; noeuds_fautifs=0
en_cours=""
while IFS="$SEP" read -r nom statut transition texte age; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    if [[ "$statut" == "active" ]]; then actifs=$((actifs + 1))
    elif [[ "$transition" == "yes" ]]; then
        transitions=$((transitions + 1)); en_cours+="${en_cours:+, }${nom} (${statut})"
        # Un cluster importé dont l'agent n'a jamais appelé reste « pending » sans fin
        [[ "$statut" =~ ^(pending|provisioning|waiting)$ ]] && (( age > 7200 )) && signaler $WARNING "cluster ${nom} : ${statut} depuis sa création, il y a $(duree "$age")"
    else signaler $CRITICAL "cluster ${nom} : ${statut}${texte:+ (${texte})}"; fi
done < <(jq -r '.data[]? | [.name, .state, (.transitioning // "no"), ((.transitioningMessage // "") | gsub("[\n]"; " ") | .[0:140]), (try (now - (.created | fromdateiso8601) | floor) catch 0)] | map(tostring) | join("\u001f")' <<< "$clusters")
wait $! || lecture_ratee
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun cluster visible avec ce jeton"; exit $UNKNOWN; }
while IFS="$SEP" read -r cluster nom statut transition; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$cluster" =~ $exclusion ]] && continue
    nombre_noeuds=$((nombre_noeuds + 1))
    [[ "$statut" =~ ^(active|cordoned|drained)$ || "$transition" == "yes" ]] && continue
    noeuds_fautifs=$((noeuds_fautifs + 1)); signaler $WARNING "nœud ${nom} de ${cluster} : ${statut}"
done < <(jq -rn 'input as $c | input as $n | ([$c.data[] | {key: .id, value: .name}] | from_entries) as $noms
    | $n.data[]? | [($noms[.clusterId] // .clusterId), (.nodeName // .hostname // .name), .state, (.transitioning // "no")] | join("\u001f")' <<< "${clusters}${noeuds}")
wait $! || lecture_ratee
mesure clusters "$total"
mesure clusters_actifs "$actifs"
mesure clusters_en_transition "$transitions"
mesure noeuds "$nombre_noeuds"
mesure noeuds_hors_service "$noeuds_fautifs" "" 1
conclure "${actifs} cluster(s) actif(s) sur ${total}, ${nombre_noeuds} nœud(s)${en_cours:+, en transition : ${en_cours}}"
