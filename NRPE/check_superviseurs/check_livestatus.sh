#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_livestatus.sh
# Description : Surveille un moteur de supervision par Livestatus (Checkmk,
#               Naemon, Nagios, Thruk) : moteur vivant, latence, contrôles et
#               notifications coupés
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_livestatus.sh <ip> [-p <n>] [-S] [-w <n>] [-c <n>]
#               [-r <n>] [-R <n>] [-m <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Livestatus lit la mémoire du moteur : une réponse prouve qu'il est vivant, là
# où l'interface web peut servir des états figés.
#
# Contrôles :
#   - Prise injoignable → CRITICAL ; connexion acceptée sans réponse →
#     CRITICAL, moteur bloqué ou accès refusé
#   - Notifications ou contrôles coupés pour tout le serveur → WARNING
#   - Latence moyenne des services contrôlés activement
#   - Services en retard de plus de -m secondes sur leur prochain contrôle, en
#     part du total
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_livestatus.sh 192.0.2.10
#
#   Site Checkmk, chiffré d'origine :
#   ./check_livestatus.sh 192.0.2.10 -S
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_livestatus.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=6557
tls=0
latence_warn=10
latence_crit=60
retard_warn=5
retard_crit=20
marge=300
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Livestatus (premier argument)
  -p  Port (défaut 6557)
  -S  Connexion chiffrée (réglage d'origine de Checkmk)
  -w  Latence moyenne des contrôles en secondes, WARNING (défaut 10)
  -c  Latence moyenne des contrôles en secondes, CRITICAL (défaut 60)
  -r  Services en retard sur leur prochain contrôle en %, WARNING (défaut 5)
  -R  Services en retard sur leur prochain contrôle en %, CRITICAL (défaut 20)
  -m  Retard toléré avant de compter un service en secondes (défaut 300)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Sw:c:r:R:m:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) tls=1 ;;
        w) latence_warn="$OPTARG" ;;
        c) latence_crit="$OPTARG" ;;
        r) retard_warn="$OPTARG" ;;
        R) retard_crit="$OPTARG" ;;
        m) marge="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port latence_warn latence_crit retard_warn retard_crit marge delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Livestatus ${hote}"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Part de $1 dans $2, en pourcentage à une décimale
pourcent() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", (b > 0) ? a * 100 / b : 0 }'
}

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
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

# Pose une question à Livestatus et range la réponse JSON dans la variable nommée $1
demander() {
    local texte_lu retour_lu question_lue
    question_lue=$(printf '%s\nOutputFormat: json\nColumnHeaders: off\nResponseHeader: fixed16\nKeepAlive: off\n\n.' "$2")
    question_lue=${question_lue%.}
    if (( tls == 1 )); then
        command -v openssl >/dev/null 2>&1 || { echo "UNKNOWN - openssl introuvable"; exit $UNKNOWN; }
        texte_lu=$(printf '%s' "$question_lue" | timeout "$delai" openssl s_client -quiet -verify_quiet -connect "${adresse}:${port}" 2>/dev/null)
    else
        # shellcheck disable=SC2016 # développé par le bash lancé, pas ici
        texte_lu=$(QUESTION="$question_lue" timeout "$delai" bash -c 'exec 3<>"/dev/tcp/$1/$2" || exit 9; printf "%s" "$QUESTION" >&3; cat <&3' _ "$hote" "$port" 2>/dev/null)
    fi
    retour_lu=$?
    if [[ "$texte_lu" != [0-9][0-9][0-9]\ * ]]; then
        if (( retour_lu == 9 )); then echo "CRITICAL - ${prefixe} : injoignable sur le port ${port}"
        elif (( retour_lu == 124 && ${#texte_lu} == 0 )); then echo "CRITICAL - ${prefixe} : aucune réponse en ${delai} s"
        else echo "CRITICAL - ${prefixe} : aucune réponse sur le port ${port} (arrêté, accès filtré, ou chiffrement $( (( tls == 1 )) && echo "absent : retirer -S" || echo "exigé : ajouter -S"))"; fi
        exit $CRITICAL
    fi
    if [[ "${texte_lu:0:3}" != "200" ]]; then
        [[ "${3:-}" == "facultatif" ]] && return 1
        echo "UNKNOWN - ${prefixe} : question refusée ($(tail -n +2 <<< "$texte_lu" | head -1 | tr '|' '/' | cut -c1-120))"
        exit $UNKNOWN
    fi
    texte_lu=${texte_lu#*$'\n'}
    jq -e 'type == "array"' <<< "$texte_lu" >/dev/null 2>&1 || lecture_ratee
    printf -v "$1" '%s' "$texte_lu"
}
adresse=$hote
[[ "$hote" == *:* ]] && adresse="[${hote}]"
demander statut "GET status
Columns: program_version program_start enable_notifications execute_service_checks execute_host_checks livestatus_version"
IFS="$SEP" read -r version debut notifications controles_services controles_hotes livestatus < <(jq -r '.[0] | map(tostring) | join("\u001f")' <<< "$statut")
wait $! || lecture_ratee
[[ "$debut" =~ ^[0-9]+$ ]] || lecture_ratee
maintenant=$(date +%s)
demander chiffres "GET services
Filter: active_checks_enabled = 1
Stats: avg latency
Stats: state >= 0
Stats: next_check < $((maintenant - ${marge%.*}))
Stats: state != 0"
IFS="$SEP" read -r latence actifs retard enpanne < <(jq -r '.[0] | [((.[0] // 0) * 100 | round / 100), .[1], .[2], .[3]] | map(tostring) | join("\u001f")' <<< "$chiffres")
wait $! || lecture_ratee
demander tous "GET services
Stats: state >= 0"
demander parc "GET hosts
Stats: state >= 0
Stats: state != 0"
services=$(jq -r '.[0][0]' <<< "$tous")
IFS="$SEP" read -r hotes hotes_enpanne < <(jq -r '.[0] | map(tostring) | join("\u001f")' <<< "$parc")
wait $! || lecture_ratee
[[ "$notifications" == "1" ]] || signaler $WARNING "notifications coupées pour tout le serveur"
[[ "$controles_services" == "1" ]] || signaler $WARNING "contrôles de services coupés pour tout le serveur"
[[ "$controles_hotes" == "1" ]] || signaler $WARNING "contrôles d'hôtes coupés pour tout le serveur"
comparer "$latence" "$latence_warn" "$latence_crit" "latence moyenne de ${latence} s"
part=$(pourcent "$retard" "$actifs")
comparer "$part" "$retard_warn" "$retard_crit" "${retard} service(s) en retard sur ${actifs}, soit ${part} %"
mesure latence "$latence" s "$latence_warn" "$latence_crit"
mesure services_en_retard "$part" % "$retard_warn" "$retard_crit"
mesure services "$services"
mesure services_en_anomalie "$enpanne"
mesure hotes "$hotes"
mesure hotes_en_anomalie "$hotes_enpanne"
conclure "moteur ${version}, ${hotes} hôte(s), ${services} service(s), latence moyenne de ${latence} s, en marche depuis $(duree $((maintenant - debut)))"
