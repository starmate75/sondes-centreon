#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_solr.sh
# Description : Supervise un serveur Apache Solr : cœurs en échec, répliques
#               SolrCloud hors service, mémoire Java et fraîcheur de l'index
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_solr.sh <ip> [-p <n>] [-S] [-k] [-e <valeur>] [-m <n>]
#               [-a <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un cœur Solr dont l'index est abîmé échoue au chargement, et Solr démarre
# sans lui. En SolrCloud, une réplique en reconstruction (recovering) laisse la
# recherche fonctionner, sans plus aucune marge.
#
# Contrôles :
#   - injoignable, ou cœur en échec de chargement → CRITICAL
#   - SolrCloud : partition sans meneur → CRITICAL ; réplique hors service →
#     WARNING
#   - cœur ou collection exigé (-e) absent → CRITICAL
#   - mémoire Java ≥ -m % (défaut 90) → WARNING
#   - dernière modification d'un cœur il y a ≥ -a heures (facultatif) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/solr_credentials.conf ;
# facultatif) :
# Si l'authentification est active :
#   SOLR_USER="..."
#   SOLR_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_solr.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_solr.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8983
https=0
insecure=0
exiges=""
memoire_warning=90
age_warning=""
fichier_creds="/etc/centreon/solr_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Solr (premier argument)
  -p  Port (défaut 8983)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -e  Cœurs ou collections qui doivent exister, séparés par des virgules
  -m  Mémoire Java avant WARNING, en % (défaut 90)
  -a  Âge de la dernière modification d'un cœur avant WARNING, en heures
      (facultatif)
  -C  Fichier d'identifiants (défaut /etc/centreon/solr_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Ske:m:a:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        e) exiges="$OPTARG" ;;
        m) memoire_warning="$OPTARG" ;;
        a) age_warning="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port memoire_warning age_warning delai; do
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
prefixe="Solr ${hote}"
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

[[ -n "${SOLR_USER:-}" ]] && compte_curl "$SOLR_USER" "${SOLR_PASS:-}"

appel_json "/solr/admin/info/system?wt=json" systeme
IFS="$SEP" read -r version mode taux < <(jq -r '[.lucene."solr-spec-version" // "?", .mode // "std", ((.jvm.memory.raw."used%" // 0) | floor)] | map(tostring) | join("\u001f")' <<< "$systeme")
appel_json "/solr/admin/cores?action=STATUS&wt=json" coeurs
documents=0; total=0; noms_presents=" "
while IFS="$SEP" read -r nom erreur; do
    [[ -n "$nom" ]] && signaler $CRITICAL "cœur ${nom} en échec : ${erreur}"
done < <(jq -r '.initFailures // {} | to_entries[] | [.key, (.value | tostring | .[0:140] | gsub("\n"; " "))] | join("\u001f")' <<< "$coeurs")
while IFS="$SEP" read -r nom nombre age; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1)); documents=$((documents + nombre)); noms_presents+="${nom} "
    [[ -n "$age_warning" && -n "$age" ]] && comparer "$age" "$age_warning" "" "cœur ${nom} sans modification depuis ${age} h"
done < <(jq -r '.status // {} | to_entries[] | .value | [.name, .index.numDocs // 0,
    (.index.lastModified // "" | if . == "" then "" else (now - (sub("\\.[0-9]+Z$"; "Z") | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime)) / 3600 | floor end)] | map(tostring) | join("\u001f")' <<< "$coeurs")
texte="${total} cœur(s)"
if [[ "$mode" == "solrcloud" ]]; then
    appel_json "/solr/admin/collections?action=CLUSTERSTATUS&wt=json" grappe
    collections=0; hors_service=0
    while IFS="$SEP" read -r genre nom detail; do
        case $genre in
            collection) collections=$((collections + 1)); noms_presents+="${nom} " ;;
            meneur) signaler $CRITICAL "partition ${nom} sans meneur" ;;
            replique) hors_service=$((hors_service + 1)); signaler $WARNING "réplique ${nom} ${detail}" ;;
        esac
    done < <(jq -r '.cluster | (.live_nodes // []) as $vivants | .collections // {} | to_entries[] | .key as $c | ["collection", $c, ""],
        (.value.shards | to_entries[] | select(.value.state == "active") | .key as $s
            | (if any(.value.replicas[]; .leader == "true" and (.node_name as $n | $vivants | index($n) != null)) then empty else ["meneur", "\($c)/\($s)", ""] end),
              (.value.replicas | to_entries[] | (if (.value.node_name as $n | $vivants | index($n)) == null then "sur un nœud arrêté" else .value.state end) as $e
                | select($e != "active") | ["replique", "\($c)/\($s)/\(.value.core)", $e])) | join("\u001f")' <<< "$grappe")
    noeuds=$(jq '.cluster.live_nodes | length' <<< "$grappe")
    mesure noeuds "$noeuds"
    mesure repliques_hors_service "$hors_service" "" 1
    texte="SolrCloud à ${noeuds} nœud(s), ${collections} collection(s)"
fi
IFS=',' read -r -a liste <<< "$exiges"
for nom in "${liste[@]}"; do
    [[ "$noms_presents" == *" ${nom} "* ]] || signaler $CRITICAL "${nom} absent"
done
comparer "$taux" "$memoire_warning" "" "mémoire Java à ${taux} %"
mesure coeurs "$total"
mesure documents "$documents"
mesure memoire "$taux" % "$memoire_warning"
conclure "version ${version}, ${texte}, ${documents} document(s), mémoire Java à ${taux} %"
