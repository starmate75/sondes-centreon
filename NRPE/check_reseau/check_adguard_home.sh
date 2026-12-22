#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_adguard_home.sh
# Description : Supervise AdGuard Home : protection coupée, listes périmées,
#               temps de réponse et résolveur amont lent
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_adguard_home.sh <ip> [-p <n>] [-S] [-k] [-j <n>]
#               [-l <n>] [-m <n>] [-D] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La protection coupée depuis l'interface reste coupée, et le serveur DNS
# répond toujours. Un résolveur amont lent, lui, ralentit toutes les machines
# du réseau ; AdGuard mesure le temps de chacun et ne prévient pas.
#
# Contrôles :
#   - serveur DNS arrêté → CRITICAL
#   - protection ou filtrage coupés → WARNING, sauf avec -D
#   - liste active plus vieille que -j jours (défaut 10), ou vide → WARNING
#   - temps moyen de traitement ≥ -l ms (défaut 200) → WARNING, avec le
#     résolveur le plus lent
#   - moins de -m requêtes (défaut 1) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/adguard_credentials.conf) :
# Compte de l'interface web :
#   ADGUARD_USER="sonde"
#   ADGUARD_PASS="<mot de passe>"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_adguard_home.sh 192.0.2.10
#
#   Interface derrière un mandataire HTTPS :
#   ./check_adguard_home.sh 192.0.2.10 -S -p 443
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_adguard_home.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=3000
https=0
insecure=0
jours=10
latence=200
minimum=1
sans_protection=0
fichier_creds="/etc/centreon/adguard_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur AdGuard Home (premier argument)
  -p  Port (défaut 3000)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -j  Âge des listes de filtrage avant WARNING, en jours (défaut 10)
  -l  Temps moyen de traitement avant WARNING, en ms (défaut 200)
  -m  Nombre minimal de requêtes sur la période des statistiques avant WARNING
      (défaut 1)
  -D  Ne pas signaler la protection coupée
  -C  Fichier d'identifiants (défaut /etc/centreon/adguard_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skj:l:m:DC:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        j) jours="$OPTARG" ;;
        l) latence="$OPTARG" ;;
        m) minimum="$OPTARG" ;;
        D) sans_protection=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port jours latence minimum delai; do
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
for variable in ADGUARD_USER ADGUARD_PASS; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="AdGuard Home ${hote}"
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

compte_curl "$ADGUARD_USER" "$ADGUARD_PASS"

appel_json '/control/status' statut
appel_json '/control/stats' mesures
appel_json '/control/filtering/status' filtres
[[ "$(jq -r '.running' <<< "$statut")" == "true" ]] || signaler $CRITICAL "serveur DNS arrêté"
if (( sans_protection == 0 )); then
    reprise=$(jq -r '(.protection_disabled_duration // 0) / 1000 | floor' <<< "$statut")
    if [[ "$(jq -r '.protection_enabled' <<< "$statut")" != "true" ]]; then signaler $WARNING "protection coupée$( (( reprise > 0 )) && echo ", reprise dans $(duree "$reprise")" || echo " sans limite de durée")"
    elif [[ "$(jq -r '.enabled' <<< "$filtres")" != "true" ]]; then signaler $WARNING "filtrage par listes désactivé"; fi
fi
nb=0; regles=0; pire=0; maintenant=$(date +%s)
while IFS="$SEP" read -r nom date_maj n; do
    [[ -z "$nom" ]] && continue
    nb=$((nb + 1)); regles=$((regles + n)); (( n == 0 )) && signaler $WARNING "liste ${nom} vide"
    t=$(date -d "$date_maj" +%s 2>/dev/null) || continue
    age=$((maintenant - t)); (( age > pire )) && pire=$age
    (( age > ${jours%.*} * 86400 )) && signaler $WARNING "liste ${nom} rafraîchie il y a $(duree "$age") (seuil ${jours} j)"
done < <(jq -r '.filters[]? | select(.enabled) | [.name, (.last_updated // ""), (.rules_count // 0 | tostring)] | join("\u001f")' <<< "$filtres")
wait $! || lecture_ratee
IFS="$SEP" read -r requetes bloquees moyenne lent lent_ms < <(jq -r '((.top_upstreams_avg_time // []) | map(to_entries[]) | max_by(.value)) as $l | [(.num_dns_queries // 0), (.num_blocked_filtering // 0), ((.avg_processing_time // 0) * 1000 | round), ($l.key // ""), (($l.value // 0) * 1000 | round)] | map(tostring) | join("\u001f")' <<< "$mesures")
wait $! || lecture_ratee
(( requetes < ${minimum%.*} )) && signaler $WARNING "${requetes} requête(s), plus personne ne l'interroge"
comparer "$moyenne" "$latence" "" "traitement en ${moyenne} ms en moyenne${lent:+, résolveur le plus lent ${lent} (${lent_ms} ms)}"
part=$(( requetes > 0 ? bloquees * 100 / requetes : 0 ))
mesure requetes "$requetes"
mesure part_bloquee "$part" "%"
mesure traitement "$moyenne" "ms" "$latence"
mesure regles "$regles"
mesure age_des_listes "$pire" "s" "$((${jours%.*} * 86400))"
conclure "version $(jq -r '.version // "?"' <<< "$statut"), ${requetes} requête(s) dont ${part} % bloquées, traitement en ${moyenne} ms, ${nb} liste(s) et ${regles} règles"
