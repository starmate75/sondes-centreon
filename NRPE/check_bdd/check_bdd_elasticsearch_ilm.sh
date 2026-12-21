#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_elasticsearch_ilm.sh
# Description : Vérifie la gestion du cycle de vie d'Elasticsearch : ILM
#               arrêté, index bloqués sur une étape en erreur (rollover,
#               shrink, suppression), et politiques de snapshot SLM dont la
#               dernière exécution a échoué ou qui n'ont pas réussi depuis
#               trop longtemps
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_bdd_elasticsearch_ilm.sh <ip> [-p <port>] [-S] [-k]
#               [-C <credentials>] [-w <heures>] [-c <heures>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# ILM fait tourner les index (rollover), les déplace vers des nœuds moins
# chers puis les supprime. Quand une étape échoue (alias de rollover absent,
# index trop gros pour un shrink, nœud cible inexistant), l'index reste
# figé dans l'étape ERROR : il n'est plus jamais supprimé, ou bien l'index
# d'écriture n'est plus jamais tourné et grossit sans limite. Rien
# n'apparaît dans l'état du cluster, qui reste vert.
# SLM planifie les snapshots : un dépôt S3 devenu inaccessible fait échouer
# chaque exécution, en silence là aussi.
#
# Contrôles :
#   - ILM arrêté (STOPPED ou STOPPING)                → WARNING
#   - index dans l'étape ERROR                        → WARNING, CRITICAL au-delà de 10
#   - politique SLM : dernier échec après la dernière
#     réussite                                       → CRITICAL
#   - politique SLM sans réussite depuis ≥ -w / -c h  → WARNING / CRITICAL (défaut 26 / 50)
# OpenSearch (ISM au lieu d'ILM) et absence de licence ILM → UNKNOWN.
#
# Fichier d'identifiants (-C, défaut /etc/centreon/elasticsearch_credentials.conf,
# commun aux sondes Elasticsearch) :
#   ES_USER="supervision"
#   ES_PASSWORD="..."
# Rôle requis : privilèges de cluster « read_ilm » et « read_slm », et
# « view_index_metadata » sur tous les index.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Cluster local :
#   ./check_bdd_elasticsearch_ilm.sh 127.0.0.1
#
#   Snapshots horaires :
#   ./check_bdd_elasticsearch_ilm.sh 10.32.72.23 -w 3 -c 6
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_elasticsearch_ilm.sh $HOSTADDRESS$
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
age_warning=26
age_critical=50
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse d'un nœud du cluster (premier argument)
  -p  Port (défaut 9200)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -C  Fichier d'identifiants ES_USER / ES_PASSWORD (défaut /etc/centreon/elasticsearch_credentials.conf)
  -w  Politique SLM sans réussite depuis tant d'heures avant WARNING (défaut 26)
  -c  Politique SLM sans réussite depuis tant d'heures avant CRITICAL (défaut 50)
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:SkC:w:c:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) age_warning="$OPTARG" ;;
        c) age_critical="$OPTARG" ;;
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

appel "/_ilm/status" ilm "400 404"
[[ "$code_http" != "200" ]] && { echo "UNKNOWN - ${prefixe} : ILM indisponible (OpenSearch, ou fonction absente de la licence)"; exit $UNKNOWN; }
# only_errors=true omet les erreurs retentées automatiquement, qui alternent
# entre ERROR et nouvelle tentative ; pendant la tentative seul
# failed_step_retry_count trahit la boucle
appel "/*/_ilm/explain?filter_path=indices.*.index,indices.*.policy,indices.*.step,indices.*.failed_step,indices.*.failed_step_retry_count,indices.*.step_info.reason" explication
erreurs=$(jq '{indices: ((.indices // {}) | with_entries(select(.value.step == "ERROR" or .value.failed_step != null or (.value.failed_step_retry_count // 0) > 0)))}' <<< "$explication")
appel "/_slm/policy" slm "400 404"
[[ "$code_http" != "200" ]] && slm='{}'

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

mode=$(jq -r '.operation_mode' <<< "$ilm")
[[ "$mode" != "RUNNING" ]] && signaler $WARNING "ILM ${mode} : rollover et suppressions suspendus"

nb_erreurs=$(jq '(.indices // {}) | length' <<< "$erreurs")
if (( nb_erreurs > 0 )); then
    detail=$(jq -r '(.indices // {}) | to_entries | .[0].value | "\(.index) (politique \(.policy), étape \(.failed_step // .step // "?")\(if .failed_step_retry_count then ", \(.failed_step_retry_count) tentatives" else "" end) : \((.step_info.reason // "nouvelle tentative en cours") | gsub("[|;\n]"; " ") | .[0:120]))"' <<< "$erreurs")
    niveau=$WARNING
    (( nb_erreurs > 10 )) && niveau=$CRITICAL
    signaler $niveau "${nb_erreurs} index bloqué(s) dans une étape ILM en erreur, dont ${detail}"
fi

maintenant=$(date +%s)
nb_politiques=0
while IFS=$'\x1f' read -r nom succes echec raison; do
    [[ -z "$nom" ]] && continue
    nb_politiques=$((nb_politiques + 1))
    if (( echec > succes )); then
        signaler $CRITICAL "snapshot SLM ${nom} en échec : ${raison}"
        continue
    fi
    if (( succes == 0 )); then
        signaler $WARNING "politique SLM ${nom} sans aucun snapshot réussi"
        continue
    fi
    age=$(( (maintenant - succes / 1000) / 3600 ))
    if (( age >= age_critical )); then
        signaler $CRITICAL "politique SLM ${nom} : dernier snapshot réussi il y a ${age} h"
    elif (( age >= age_warning )); then
        signaler $WARNING "politique SLM ${nom} : dernier snapshot réussi il y a ${age} h"
    fi
done < <(jq -r 'to_entries[] | [.key, ((.value.last_success.time // 0) | tostring), ((.value.last_failure.time // 0) | tostring), ((.value.last_failure.details // "") | gsub("[|;\n]"; " ") | .[0:120])] | join("\u001f")' <<< "$slm")

perfdata="'index_en_erreur'=${nb_erreurs};0;10;0 'politiques_slm'=${nb_politiques};;;0"
texte_ok="ILM ${mode}, aucun index en erreur, ${nb_politiques} politique(s) SLM à jour"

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
