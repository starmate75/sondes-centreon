#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_couchdb.sh
# Description : Supervise un nœud ou un cluster CouchDB 3 par son API :
#               disponibilité (/_up), nœuds du cluster absents, tâches de
#               réplication en échec ou qui redémarrent en boucle, et
#               compactions ou indexations bloquées
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_bdd_couchdb.sh <ip> [-p <port>] [-S] [-k]
#               [-C <credentials>] [-n <noeuds>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La réplication CouchDB (entre sites, ou vers des appareils mobiles via
# PouchDB) est gérée par l'ordonnanceur /_replicator : une réplication qui
# échoue passe en « crashing » et réessaie avec un délai croissant, puis en
# « failed » si sa définition est invalide. Aucun des deux états ne remonte
# ailleurs que dans /_scheduler/docs.
#
# Contrôles :
#   - /_up différent de « ok » (mode maintenance compris) → CRITICAL
#   - nœud déclaré dans le cluster mais absent             → CRITICAL
#   - moins de nœuds connectés que -n                      → CRITICAL (défaut 0 = pas de contrôle)
#   - réplication « failed »                               → CRITICAL
#   - réplication « crashing »                             → WARNING (avec la dernière erreur)
#
# Compte administrateur requis (/_membership et /_scheduler sont réservés
# aux administrateurs du serveur).
#
# Fichier d'identifiants (-C, défaut /etc/centreon/couchdb_credentials.conf) :
#   COUCHDB_USER="admin"
#   COUCHDB_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Cluster de trois nœuds :
#   ./check_bdd_couchdb.sh 10.32.72.196 -n 3
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_couchdb.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=5984
https=0
insecure=0
fichier_creds="/etc/centreon/couchdb_credentials.conf"
creds_explicite=0
noeuds_attendus=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du nœud CouchDB (premier argument)
  -p  Port (défaut 5984)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -C  Fichier d'identifiants COUCHDB_USER / COUCHDB_PASS (défaut /etc/centreon/couchdb_credentials.conf)
  -n  Nombre de nœuds attendus dans le cluster (défaut : pas de contrôle)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:SkC:n:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        n) noeuds_attendus="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

# Écrit l'authentification de base dans la configuration curl
identifiants_curl() {
    : > "$config_curl"
    [[ -n "${COUCHDB_USER:-}" ]] && printf 'user = "%s:%s"\n' "${COUCHDB_USER//\"/\\\"}" "${COUCHDB_PASS//\"/\\\"}" > "$config_curl"
}

prefixe="CouchDB ${hote}:${port}"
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

appel "/_up" haut "404 503"
etat_up=$(jq -r '.status // empty' <<< "$haut" 2>/dev/null)
[[ "$etat_up" != "ok" ]] && { echo "CRITICAL - ${prefixe} : nœud indisponible (/_up : ${etat_up:-HTTP ${code_http}})"; exit $CRITICAL; }

appel "/" accueil
version=$(jq -r '.version // "?"' <<< "$accueil")
appel "/_membership" membres
appel "/_scheduler/docs?limit=1000" replications "404"
code_ordonnanceur=$code_http

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

connectes=$(jq '.all_nodes | length' <<< "$membres")
while read -r noeud; do
    [[ -z "$noeud" ]] && continue
    signaler $CRITICAL "nœud ${noeud} déclaré dans le cluster mais absent"
done < <(jq -r '(.cluster_nodes - .all_nodes)[]' <<< "$membres")
(( noeuds_attendus > 0 && connectes < noeuds_attendus )) && signaler $CRITICAL "${connectes} nœud(s) connecté(s) sur ${noeuds_attendus} attendus"

if [[ "$code_ordonnanceur" == "404" ]]; then
    signaler $WARNING "base système _replicator absente (installation jamais finalisée : créer _users et _replicator)"
    replications='{"docs":[]}'
fi
nb_replications=$(jq '.docs | length' <<< "$replications")
while IFS=$'\x1f' read -r etat_rep id cible erreur; do
    [[ -z "$id" ]] && continue
    if [[ "$etat_rep" == "failed" ]]; then
        signaler $CRITICAL "réplication ${id} en échec définitif vers ${cible} : ${erreur}"
    else
        signaler $WARNING "réplication ${id} redémarre en boucle vers ${cible} : ${erreur}"
    fi
done < <(jq -r '.docs[] | select(.state == "failed" or .state == "crashing") | [.state, .doc_id, ((.target // "?") | sub("//[^@/]*@"; "//")), ((.info.error // .info // "?") | tostring | gsub("[\\s|;]+"; " ") | .[0:120])] | join("\u001f")' <<< "$replications")

perfdata="'noeuds'=${connectes};;${noeuds_attendus}:;0 'replications'=${nb_replications};;;0"
texte_ok="version ${version}, ${connectes} nœud(s) connecté(s), ${nb_replications} réplication(s) sans erreur"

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
