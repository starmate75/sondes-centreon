#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_influxdb.sh
# Description : Supervise un serveur InfluxDB 1.8+ ou 2.x par son API HTTP :
#               santé (/health), disponibilité (/ready), temps de réponse,
#               et tâches planifiées dont la dernière exécution a échoué
#               (InfluxDB 2, avec jeton)
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_bdd_influxdb.sh <ip> [-p <port>] [-S] [-k]
#               [-C <credentials>] [-w <ms>] [-c <ms>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# /health répond « pass » ou « fail » sans authentification. Avec un jeton
# en lecture (INFLUX_TOKEN), la sonde liste aussi les tâches InfluxDB 2
# (sous-échantillonnage, alertes, recopie entre buckets) : une tâche Flux qui
# échoue le fait en silence, les données agrégées cessent simplement d'être
# écrites. Toute tâche active dont la dernière exécution a échoué →
# WARNING, avec son message d'erreur.
#
# Contrôles :
#   - injoignable, /health en « fail »        → CRITICAL
#   - /ready différent de « ready » (2.x)     → CRITICAL (démarrage, chargement des index)
#   - temps de réponse de /health ≥ -w / -c ms (défaut 1000 / 5000)
#   - tâche active en échec                   → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/influxdb_credentials.conf ;
# absent = santé seule) :
#   INFLUX_TOKEN="..."      (jeton en lecture, InfluxDB 2)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur local :
#   ./check_bdd_influxdb.sh 127.0.0.1
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_influxdb.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=8086
https=0
insecure=0
fichier_creds="/etc/centreon/influxdb_credentials.conf"
creds_explicite=0
temps_warning=1000
temps_critical=5000
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur InfluxDB (premier argument)
  -p  Port (défaut 8086)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -C  Fichier d'identifiants INFLUX_TOKEN (défaut /etc/centreon/influxdb_credentials.conf)
  -w  Temps de réponse avant WARNING, en ms (défaut 1000)
  -c  Temps de réponse avant CRITICAL, en ms (défaut 5000)
  -t  Délai maximum en secondes (défaut 10)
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
        w) temps_warning="$OPTARG" ;;
        c) temps_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

# Écrit l'en-tête du jeton dans la configuration curl
identifiants_curl() {
    : > "$config_curl"
    [[ -n "${INFLUX_TOKEN:-}" ]] && printf 'header = "Authorization: Token %s"\n' "${INFLUX_TOKEN//\"/\\\"}" > "$config_curl"
}

prefixe="InfluxDB ${hote}:${port}"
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

debut=$(date +%s%N)
appel "/health" sante "503"
temps=$(( ($(date +%s%N) - debut) / 1000000 ))
statut=$(jq -r '.status // empty' <<< "$sante" 2>/dev/null)
version=$(jq -r '.version // "?"' <<< "$sante" 2>/dev/null)
[[ "$statut" != "pass" ]] && { echo "CRITICAL - ${prefixe} : santé en échec (${statut:-réponse illisible} : $(jq -r '.message // empty' <<< "$sante" 2>/dev/null | cut -c1-120))"; exit $CRITICAL; }

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

appel "/ready" pret "404 503"
if [[ "$code_http" != "404" ]]; then
    [[ "$(jq -r '.status // empty' <<< "$pret" 2>/dev/null)" != "ready" ]] && signaler $CRITICAL "serveur pas prêt (${pret:0:80})"
fi

if (( temps >= temps_critical )); then
    signaler $CRITICAL "/health répond en ${temps} ms"
elif (( temps >= temps_warning )); then
    signaler $WARNING "/health répond en ${temps} ms"
fi

texte_taches=""
if [[ -n "${INFLUX_TOKEN:-}" && "$version" == v2* || -n "${INFLUX_TOKEN:-}" && "$version" == 2* ]]; then
    appel "/api/v2/tasks?limit=500" taches
    nb_taches=$(jq '[.tasks[] | select(.status == "active")] | length' <<< "$taches")
    while IFS=$'\x1f' read -r nom erreur quand; do
        [[ -z "$nom" ]] && continue
        signaler $WARNING "tâche ${nom} en échec (${quand}) : ${erreur}"
    done < <(jq -r '.tasks[] | select(.status == "active" and .lastRunStatus == "failed") | [.name, ((.lastRunError // "") | gsub("[\n|;]"; " ") | .[0:120]), (.latestCompleted // "?")] | join("\u001f")' <<< "$taches")
    texte_taches=", ${nb_taches} tâche(s) active(s)"
fi

perfdata="'temps_reponse'=${temps}ms;${temps_warning};${temps_critical};0"
texte_ok="version ${version}, santé « pass » en ${temps} ms${texte_taches}"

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
