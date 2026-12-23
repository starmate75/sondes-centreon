#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_icinga2.sh
# Description : Surveille un serveur Icinga 2 par son API : cluster, zones,
#               latence, notifications et écriture en base
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_icinga2.sh <ip> [-p <n>] [-H] [-k] [-w <n>] [-c <n>]
#               [-f <n>] [-d <n>] [-E <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand un satellite perd le lien avec le maître, ses hôtes gardent leur
# dernier état dans l'interface. Seul l'état du cluster dit que plus rien
# n'arrive.
#
# Compte d'API (ApiUser) limité à la permission « status/query » ; « -k » est
# nécessaire avec le certificat d'origine, signé par l'autorité d'Icinga.
#
# Contrôles :
#   - API injoignable → CRITICAL
#   - Point d'accès (endpoint) déconnecté ou zone coupée → CRITICAL
#   - Notifications, contrôles d'hôtes ou de services coupés pour tout le
#     serveur → WARNING
#   - Base IDO ou export déconnecté → CRITICAL ; file d'écriture longue →
#     WARNING
#   - Latence moyenne, contrôles jamais faits
#
# Fichier d'identifiants (-C, défaut /etc/centreon/icinga2_credentials.conf) :
#   ICINGA2_UTILISATEUR="supervision"
#   ICINGA2_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_icinga2.sh 192.0.2.10
#
#   Certificat signé par l'autorité d'Icinga :
#   ./check_icinga2.sh 192.0.2.10 -k
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_icinga2.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=5665
https=1
insecure=0
latence_warn=10
latence_crit=60
file_warn=10000
demarrage=0
exclusion=""
fichier_creds="/etc/centreon/icinga2_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Icinga 2 (premier argument)
  -p  Port (défaut 5665)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -w  Latence moyenne des contrôles en secondes, WARNING (défaut 10)
  -c  Latence moyenne des contrôles en secondes, CRITICAL (défaut 60)
  -f  Éléments en attente d'écriture en base ou vers un export, WARNING (défaut
      10000)
  -d  Démarré depuis moins de tant de minutes, WARNING (défaut 0 : ignorer)
  -E  Expression régulière des points d'accès et zones à ignorer
  -C  Fichier d'identifiants (défaut /etc/centreon/icinga2_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkw:c:f:d:E:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        w) latence_warn="$OPTARG" ;;
        c) latence_crit="$OPTARG" ;;
        f) file_warn="$OPTARG" ;;
        d) demarrage="$OPTARG" ;;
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
for nombre in port latence_warn latence_crit file_warn demarrage delai; do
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
for variable in ICINGA2_UTILISATEUR ICINGA2_MOT_DE_PASSE; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Icinga 2 ${hote}"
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
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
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

compte_curl "$ICINGA2_UTILISATEUR" "$ICINGA2_MOT_DE_PASSE"

appel_json /v1/status statut
jq -e '[.results[]? | select(.name == "CIB" or .name == "IcingaApplication")] | length == 2' <<< "$statut" >/dev/null || lecture_ratee
IFS="$SEP" read -r version noeud marche latence hotes services attente problemes_vus notifications controles_hotes controles_services acces < <(jq -r '
    (.results | map({key: .name, value: .status}) | from_entries) as $s | $s.CIB as $c | $s.IcingaApplication.icingaapplication.app as $a
    | [$a.version, $a.node_name, ($c.uptime | floor), ($c.avg_latency * 100 | round / 100),
       ($c.num_hosts_up + $c.num_hosts_down + $c.num_hosts_unreachable + $c.num_hosts_pending),
       ($c.num_services_ok + $c.num_services_warning + $c.num_services_critical + $c.num_services_unknown + $c.num_services_pending),
       $c.num_services_pending, ($c.num_services_problem // 0), $a.enable_notifications, $a.enable_host_checks, $a.enable_service_checks, ($s.ApiListener.api.num_endpoints // 0)]
    | map(tostring) | join("\u001f")' <<< "$statut")
wait $! || lecture_ratee
[[ "$marche" =~ ^[0-9]+$ ]] || lecture_ratee
while IFS="$SEP" read -r nature nom detail; do
    [[ -z "$nature" ]] && continue
    [[ "$nature" != "file" && -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    case $nature in
        acces) signaler $CRITICAL "point d'accès ${nom} déconnecté" ;;
        zone) signaler $CRITICAL "zone ${nom} coupée" ;;
        liaison) signaler $CRITICAL "${nom} déconnecté" ;;
        file) comparer "$detail" "$file_warn" "" "${nom} : ${detail} éléments en attente" ;;
    esac
done < <(jq -r '.results[] | .name as $m | .status
    | (.api // empty | (.not_conn_endpoints[]? | ["acces", ., ""]), (.zones // {} | to_entries[] | select(.value.connected == false) | ["zone", .key, ""])),
      (if ($m | test("^(Ido|IcingaDB|Influx|Graphite|Elastic|Gelf|OpenTsdb|OTLP)")) then (to_entries[] | .value | objects | to_entries[] | select(.value | type == "object")
          | .key as $n | .value | (select(.connected == false) | ["liaison", ($m + " " + $n), ""]), (["file", ($m + " " + $n), (.query_queue_items // .work_queue_items // .redis_queries_pending // 0)])) else empty end)
    | map(tostring) | join("\u001f")' <<< "$statut")
wait $! || lecture_ratee
[[ "$notifications" == "true" ]] || signaler $WARNING "notifications coupées pour tout le serveur"
[[ "$controles_hotes" == "true" ]] || signaler $WARNING "contrôles d'hôtes coupés pour tout le serveur"
[[ "$controles_services" == "true" ]] || signaler $WARNING "contrôles de services coupés pour tout le serveur"
comparer "$latence" "$latence_warn" "$latence_crit" "latence moyenne de ${latence} s"
(( marche < ${demarrage%.*} * 60 )) && signaler $WARNING "redémarré il y a $(duree "$marche")"
mesure latence "$latence" s "$latence_warn" "$latence_crit"
mesure hotes "$hotes"
mesure services "$services"
mesure services_en_anomalie "$problemes_vus"
mesure jamais_controles "$attente"
mesure points_acces "$acces"
conclure "${noeud} en ${version}, ${hotes} hôte(s), ${services} service(s), latence de ${latence} s$( (( acces > 0 )) && echo ", ${acces} point(s) d'accès connecté(s)"), en marche depuis $(duree "$marche")"
