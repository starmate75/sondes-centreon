#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_redis_flux.sh
# Description : Contrôle les flux (streams) d'un Redis ou Valkey : retard des
#               groupes de consommateurs et messages lus mais jamais acquittés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_redis_flux.sh <ip> [-p <n>] [-s <valeur>] [-w <n>]
#               [-c <n>] [-a <n>] [-b <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un consommateur qui meurt après avoir lu un message l'emporte avec lui :
# Redis le garde « en attente d'acquittement » et ne le rend à personne sans
# XCLAIM ou XAUTOCLAIM. Le flux avance, ce message-là jamais.
#
# Contrôles :
#   - Redis injoignable → CRITICAL
#   - retard d'un groupe ≥ -w / -c messages (défaut 1000 / 10000 ; Redis 7 et
#     suivants)
#   - plus vieux message non acquitté ≥ -a secondes (défaut 3600) → WARNING
#   - flux demandé par -s absent → CRITICAL ; aucun flux → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/redis_flux_credentials.conf
# ; facultatif) :
# Si Redis est protégé :
#   REDIS_PASS="..."
# Si un compte ACL est utilisé :
#   REDIS_USER="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_redis_flux.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_redis_flux.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=6379
flux=""
retard_warning=1000
retard_critical=10000
attente_limite=3600
base=0
fichier_creds="/etc/centreon/redis_flux_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Redis (premier argument)
  -p  Port (défaut 6379)
  -s  Flux à contrôler, séparés par des virgules (tous ceux de la base par
      défaut, dans la limite de 200)
  -w  Messages en retard d'un groupe avant WARNING (défaut 1000)
  -c  Messages en retard d'un groupe avant CRITICAL (défaut 10000)
  -a  Âge du plus vieux message lu sans être acquitté avant WARNING, en
      secondes (défaut 3600)
  -b  Numéro de la base Redis (défaut 0)
  -C  Fichier d'identifiants (défaut /etc/centreon/redis_flux_credentials.conf)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:s:w:c:a:b:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        s) flux="$OPTARG" ;;
        w) retard_warning="$OPTARG" ;;
        c) retard_critical="$OPTARG" ;;
        a) attente_limite="$OPTARG" ;;
        b) base="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port retard_warning retard_critical attente_limite base delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in redis-cli timeout awk; do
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

prefixe="Redis flux ${hote}"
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
if [[ -n "$flux" ]]; then IFS=',' read -r -a liste <<< "$flux"
else
    # SCAN avec filtre par type (Redis 6 et suivants), 100 tours au plus : la base peut être immense
    liste=(); curseur=0
    for (( tour = 0; tour < 100; tour++ )); do
        mapfile -t lot < <(interroger scan "$curseur" count 1000 type stream)
        [[ "${lot[0]:-}" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - ${prefixe} : recherche des flux refusée (${lot[0]:0:80}), les nommer avec -s"; exit $UNKNOWN; }
        curseur=${lot[0]}
        for nom in "${lot[@]:1}"; do [[ -n "$nom" ]] && liste+=("$nom"); done
        (( curseur == 0 || ${#liste[@]} >= 200 )) && break
    done
fi
(( ${#liste[@]} == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun flux dans la base ${base}"; exit $UNKNOWN; }
maintenant=$(date +%s)
groupes=0; pire=0; plus_vieux=0; non_acquittes=0; sans_retard=0
for nom in "${liste[@]}"; do
    reponse=$(interroger xinfo groups "$nom")
    case $reponse in
        *"no such key"*) signaler $CRITICAL "flux ${nom} absent"; continue ;;
        ERR*|WRONGTYPE*|NOPERM*) signaler $UNKNOWN "flux ${nom} illisible (${reponse:0:80})"; continue ;;
    esac
    while IFS="$SEP" read -r groupe attente retard; do
        [[ -z "$groupe" ]] && continue
        groupes=$((groupes + 1)); non_acquittes=$((non_acquittes + attente))
        if [[ "$retard" =~ ^[0-9]+$ ]]; then
            (( retard > pire )) && pire=$retard
            comparer "$retard" "$retard_warning" "$retard_critical" "groupe ${nom}/${groupe} en retard de ${retard} messages"
        else
            sans_retard=$((sans_retard + 1))
        fi
        (( attente > 0 )) || continue
        # XPENDING : total, plus petit identifiant (millisecondes-séquence), ...
        premier=$(interroger xpending "$nom" "$groupe" | sed -n 2p)
        [[ "$premier" =~ ^[0-9]+- ]] || continue
        age=$((maintenant - ${premier%%-*} / 1000))
        (( age > plus_vieux )) && plus_vieux=$age
        comparer "$age" "$attente_limite" "" "groupe ${nom}/${groupe} : ${attente} message(s) lu(s) sans être acquitté(s), le plus vieux depuis $(duree "$age")"
    done < <(awk -v sep="$SEP" 'NR % 2 { cle = $0; next }
        cle == "name" { if (n != "") print n sep p sep l; n = $0; p = 0; l = "" }
        cle == "pending" { p = $0 }  cle == "lag" { l = $0 }
        END { if (n != "") print n sep p sep l }' <<< "$reponse")
done
mesure flux "${#liste[@]}"
mesure groupes "$groupes"
mesure retard_maximal "$pire" "" "$retard_warning" "$retard_critical"
mesure messages_non_acquittes "$non_acquittes"
mesure plus_vieux_non_acquitte "$plus_vieux" s "$attente_limite"
texte=""
(( sans_retard > 0 )) && texte=", retard inconnu pour ${sans_retard} groupe(s)"
conclure "${#liste[@]} flux, ${groupes} groupe(s), retard maximal ${pire} message(s), ${non_acquittes} en attente d'acquittement${texte}"
