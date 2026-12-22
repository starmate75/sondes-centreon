#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sidekiq.sh
# Description : Supervise Sidekiq (Ruby on Rails) dans son Redis : attente dans
#               les files, processus en marche, tâches abandonnées
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_sidekiq.sh <ip> [-p <n>] [-w <n>] [-c <n>] [-a <n>]
#               [-n <n>] [-b <n>] [-x <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le nombre de tâches en file dit peu de chose : mille tâches d'une
# milliseconde ne gênent personne. L'âge de la plus vieille, lui, mesure ce que
# l'utilisateur attend. Redis suffit à le lire, sans l'interface web de
# Sidekiq.
#
# Contrôles :
#   - Redis injoignable → CRITICAL
#   - moins de -n processus actifs depuis une minute (défaut 1) → CRITICAL
#   - attente dans une file ≥ -w / -c secondes (défaut 300 / 1800)
#   - tâches abandonnées après tous leurs essais ≥ -a (défaut 1) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/sidekiq_credentials.conf ;
# facultatif) :
# Si Redis est protégé :
#   REDIS_PASS="..."
# Si un compte ACL est utilisé :
#   REDIS_USER="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_sidekiq.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_sidekiq.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
port=6379
attente_warning=300
attente_critical=1800
abandons=1
minimum=1
base=0
exclusion=""
fichier_creds="/etc/centreon/sidekiq_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Redis utilisé par Sidekiq (premier argument)
  -p  Port (défaut 6379)
  -w  Attente de la plus vieille tâche d'une file avant WARNING, en secondes
      (défaut 300)
  -c  Attente de la plus vieille tâche d'une file avant CRITICAL, en secondes
      (défaut 1800)
  -a  Tâches définitivement abandonnées avant WARNING (défaut 1)
  -n  Nombre minimal de processus Sidekiq (défaut 1)
  -b  Numéro de la base Redis (défaut 0)
  -x  Expression régulière des files à ignorer
  -C  Fichier d'identifiants (défaut /etc/centreon/sidekiq_credentials.conf)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:w:c:a:n:b:x:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        w) attente_warning="$OPTARG" ;;
        c) attente_critical="$OPTARG" ;;
        a) abandons="$OPTARG" ;;
        n) minimum="$OPTARG" ;;
        b) base="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port attente_warning attente_critical abandons minimum base delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in redis-cli jq timeout; do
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

prefixe="Sidekiq ${hote}"
etat=$OK
problemes=()
perfdata=""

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

# Le mot de passe passe par l'environnement, jamais par les arguments
[[ -n "${REDIS_PASS:-}" ]] && export REDISCLI_AUTH="$REDIS_PASS"
interroger() { timeout "$delai" redis-cli -h "$hote" -p "$port" -n "$base" ${REDIS_USER:+--user "$REDIS_USER"} --raw "$@" 2>&1; }
essai=$(interroger ping)
if [[ "$essai" != *PONG* ]]; then
    case $essai in
        *NOAUTH*|*WRONGPASS*|*NOPERM*) echo "UNKNOWN - ${prefixe} : Redis refuse l'accès, identifiants à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : Redis injoignable ($(head -1 <<< "$essai" | cut -c1-120))"; exit $CRITICAL ;;
    esac
fi
maintenant=$(date +%s)
processus=0
# Un processus vivant réécrit son battement toutes les 10 s ; sa clé expire en 60 s
while read -r identite; do
    [[ -z "$identite" ]] && continue
    battement=$(interroger hget "$identite" beat)
    [[ "$battement" =~ ^[0-9.]+$ ]] && (( maintenant - ${battement%.*} < 60 )) && processus=$((processus + 1))
done < <(interroger smembers processes)
(( processus < ${minimum%.*} )) && signaler $CRITICAL "${processus} processus en marche, ${minimum} attendu(s) au moins"
files=0; taches=0; pire=0
while read -r file; do
    [[ -z "$file" ]] && continue
    [[ -n "$exclusion" && "$file" =~ $exclusion ]] && continue
    files=$((files + 1))
    nombre=$(interroger llen "queue:${file}")
    (( nombre > 0 )) || continue
    taches=$((taches + nombre))
    # Horodatage en secondes, ou en millisecondes depuis Sidekiq 8
    depot=$(interroger lindex "queue:${file}" -1 | jq -r '.enqueued_at // empty | if . > 100000000000 then . / 1000 else . end | floor' 2>/dev/null)
    [[ -n "$depot" ]] || continue
    attente=$((maintenant - depot))
    (( attente > pire )) && pire=$attente
    comparer "$attente" "$attente_warning" "$attente_critical" "file ${file} : ${nombre} tâche(s), la plus vieille attend depuis $(duree "$attente")"
done < <(interroger smembers queues)
nouveaux_essais=$(interroger zcard retry)
abandonnees=$(interroger zcard dead)
comparer "$abandonnees" "$abandons" "" "${abandonnees} tâche(s) abandonnée(s)"
(( files == 0 && processus == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune trace de Sidekiq dans la base ${base}"; exit $UNKNOWN; }
mesure processus "$processus"
mesure taches_en_file "$taches"
mesure attente_maximale "$pire" s "$attente_warning" "$attente_critical"
mesure nouveaux_essais "$nouveaux_essais"
mesure taches_abandonnees "$abandonnees" "" "$abandons"
conclure "${processus} processus, ${files} file(s), ${taches} tâche(s) en attente depuis $(duree "$pire") au plus, ${nouveaux_essais} à réessayer"
