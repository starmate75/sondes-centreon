#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_elasticsearch_shards.sh
# Description : Explique un cluster Elasticsearch ou OpenSearch jaune ou
#               rouge : shards non alloués et raison donnée par l'API
#               d'explication, occupation disque de chaque nœud par rapport
#               aux seuils d'allocation, et index passés en lecture seule par
#               le seuil d'inondation
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_elasticsearch_shards.sh <ip> [-p <port>] [-S] [-k]
#               [-C <credentials>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# check_bdd_elasticsearch.sh dit que le cluster est jaune ; celle-ci dit
# pourquoi. Les causes les plus fréquentes, toutes visibles ici :
#   - un nœud a dépassé le seuil disque « high » (90 % par défaut) : plus
#     aucun shard n'y est alloué, les réplicas restent non alloués ;
#   - le seuil « flood_stage » (95 %) est franchi : Elasticsearch pose
#     index.blocks.read_only_allow_delete sur tous les index du nœud et
#     TOUTES les écritures échouent (« FORBIDDEN/12/index read-only ») ;
#   - un réplica ne peut pas être placé faute de nœud (cluster d'un seul
#     nœud avec number_of_replicas à 1) ;
#   - l'allocation a échoué cinq fois (index.allocation.max_retries) et ne
#     sera plus retentée sans POST _cluster/reroute?retry_failed.
#
# Contrôles :
#   - shard primaire non alloué              → CRITICAL (données indisponibles)
#   - réplica non alloué                     → WARNING, avec la raison du premier
#   - disque d'un nœud ≥ seuil low / high    → WARNING / CRITICAL (seuils lus dans
#     la configuration du cluster, en pourcentage)
#   - index bloqués en lecture seule         → CRITICAL
#   - shards en cours d'initialisation ou de déplacement : indiqués
#
# Fichier d'identifiants (-C, défaut /etc/centreon/elasticsearch_credentials.conf,
# commun aux sondes Elasticsearch ; absent = sans authentification) :
#   ES_USER="supervision"
#   ES_PASSWORD="..."
# Rôle requis : privilège de cluster « monitor » et « view_index_metadata »
# sur tous les index.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Cluster local :
#   ./check_bdd_elasticsearch_shards.sh 127.0.0.1
#
#   HTTPS avec l'autorité interne non installée :
#   ./check_bdd_elasticsearch_shards.sh 10.32.72.23 -S -k
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_elasticsearch_shards.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=9200
https=0
insecure=0
fichier_creds="/etc/centreon/elasticsearch_credentials.conf"
creds_explicite=0
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse d'un nœud du cluster (premier argument)
  -p  Port (défaut 9200)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -C  Fichier d'identifiants ES_USER / ES_PASSWORD (défaut /etc/centreon/elasticsearch_credentials.conf)
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:SkC:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

# Écrit l'authentification de base dans la configuration curl
identifiants_curl() {
    : > "$config_curl"
    [[ -n "${ES_USER:-}" ]] && printf 'user = "%s:%s"\n' "${ES_USER//\"/\\\"}" "${ES_PASSWORD//\"/\\\"}" > "$config_curl"
}

prefixe="Elasticsearch ${hote}:${port}"
[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
chmod 600 "$config_curl"
if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi
# Identifiants et jeton passent par le fichier de configuration curl :
# jamais dans la liste des processus
identifiants_curl

options_curl=(-s -S --max-time "$delai" --config "$config_curl" -w '\n%{http_code}')
(( insecure == 1 )) && options_curl+=(-k)
schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"

# Appelle une ressource et range le corps dans la variable nommée $2 ; code
# HTTP dans code_http. Appelée hors sous-shell pour que ses exit terminent
# la sonde. $3 : codes HTTP tolérés en plus de 200
appel() {
    local reponse code
    reponse=$(curl "${options_curl[@]}" "${@:4}" "${base_url}$1" 2>&1)
    code=$(tail -1 <<< "$reponse")
    reponse=$(sed '$d' <<< "$reponse")
    code_http=$code
    if [[ "$code" == "200" || " ${3:-} " == *" ${code} "* ]]; then
        printf -v "$2" '%s' "$reponse"
        return 0
    fi
    case $code in
        000) echo "CRITICAL - ${prefixe} : injoignable ($(head -1 <<< "$reponse" | sed 's/^curl: ([0-9]*) //' | cut -c1-120))"; exit $CRITICAL ;;
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code} sur $1), identifiants à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code} sur $1 ($(head -c 150 <<< "$reponse" | tr '\n' ' '))"; exit $CRITICAL ;;
    esac
}

appel "/_cluster/health" sante
jq -e '.status and (.unassigned_shards != null)' <<< "$sante" &>/dev/null || { echo "UNKNOWN - ${prefixe} : réponse inattendue sur /_cluster/health"; exit $UNKNOWN; }
appel "/_cat/allocation?format=json&bytes=b" allocation
appel "/_cluster/settings?include_defaults=true&flat_settings=true" seuils
appel "/_all/_settings/index.blocks.read_only_allow_delete,index.blocks.read_only?flat_settings=true" blocages

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

# Seuil effectif : persistent, puis transient, puis défaut ; un seuil en
# valeur absolue (« 50gb ») n'est pas comparable à un pourcentage et est ignoré
seuil() {
    jq -r --arg c "cluster.routing.allocation.disk.watermark.$1" '
        (.transient[$c] // .persistent[$c] // .defaults[$c] // "") | tostring
        | if test("%$") then rtrimstr("%") else (if test("^0?\\.[0-9]+$") then (tonumber * 100 | tostring) else "" end) end' <<< "$seuils"
}
seuil_bas=$(seuil low); seuil_haut=$(seuil high); seuil_inondation=$(seuil flood_stage)
seuil_bas=${seuil_bas:-85}; seuil_haut=${seuil_haut:-90}; seuil_inondation=${seuil_inondation:-95}

read -r statut primaires_na total_na initialisation deplacement noeuds <<< "$(jq -r '[.status, (.unassigned_primary_shards // -1), .unassigned_shards, .initializing_shards, .relocating_shards, .number_of_nodes] | @sh' <<< "$sante" | tr -d "'")"

if (( total_na > 0 )); then
    appel "/_cluster/allocation/explain" explication "400"
    raison=""
    if [[ "$code_http" == "200" ]]; then
        # L'explication générale est un texte d'aide ; la raison utile est
        # celle du premier décideur qui refuse l'allocation
        raison=$(jq -r '"\(.index)[\(.shard)] \(if .primary then "primaire" else "réplica" end) (\(.unassigned_info.reason // "?")) : \(([.node_allocation_decisions[]?.deciders[]? | select(.decision == "NO") | .explanation][0] // .allocate_explanation // .explanation // "?") | gsub("[|;]"; ","))"' <<< "$explication" | cut -c1-220)
    fi
    # unassigned_primary_shards n'existe que depuis Elasticsearch 8.9 : le
    # statut rouge le remplace sur les versions antérieures et OpenSearch
    if (( primaires_na > 0 )) || [[ "$statut" == "red" ]]; then
        signaler $CRITICAL "${total_na} shard(s) non alloué(s) dont des primaires (données indisponibles) / ${raison}"
    else
        signaler $WARNING "${total_na} réplica(s) non alloué(s) / ${raison}"
    fi
fi

disque_max=0
while IFS=$'\x1f' read -r noeud pct; do
    [[ -z "$noeud" || "$noeud" == "UNASSIGNED" || -z "$pct" ]] && continue
    (( pct > disque_max )) && disque_max=$pct
    if (( pct >= seuil_inondation )); then
        signaler $CRITICAL "disque de ${noeud} à ${pct} % (seuil d'inondation ${seuil_inondation} % : index en lecture seule)"
    elif (( pct >= seuil_haut )); then
        signaler $CRITICAL "disque de ${noeud} à ${pct} % (seuil haut ${seuil_haut} % : shards déplacés hors du nœud)"
    elif (( pct >= seuil_bas )); then
        signaler $WARNING "disque de ${noeud} à ${pct} % (seuil bas ${seuil_bas} % : plus de nouveaux shards)"
    fi
done < <(jq -r '.[] | [.node, (."disk.percent" // "")] | join("\u001f")' <<< "$allocation")

bloques=$(jq -r '[to_entries[] | select((.value.settings["index.blocks.read_only_allow_delete"] // .value.settings["index.blocks.read_only"] // "false") == "true") | .key] | if length > 0 then "\(length) index en lecture seule : \(.[0:5] | join(", "))\(if length > 5 then "…" else "" end)" else "" end' <<< "$blocages")
[[ -n "$bloques" ]] && signaler $CRITICAL "$bloques"

perfdata="'non_alloues'=${total_na};0;;0 'initialisation'=${initialisation};;;0 'deplacement'=${deplacement};;;0 'disque_max'=${disque_max}%;${seuil_bas};${seuil_haut};0;100"
texte_ok="statut ${statut}, ${noeuds} nœud(s), tous les shards alloués, disque maximal ${disque_max} % (seuils ${seuil_bas}/${seuil_haut}/${seuil_inondation} %)"
(( initialisation + deplacement > 0 )) && texte_ok+=", ${initialisation} shard(s) en initialisation et ${deplacement} en déplacement"

if (( etat != OK )); then
    etiquette="WARNING"
    (( etat == CRITICAL )) && etiquette="CRITICAL"
    (( etat == UNKNOWN )) && etiquette="UNKNOWN"
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "${etiquette} - ${prefixe} : ${detail% / } | ${perfdata}"
    exit $etat
fi
echo "OK - ${prefixe} : ${texte_ok} | ${perfdata}"
exit $OK
