#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kafka_repertoires.sh
# Description : Contrôle les répertoires de données des courtiers Kafka :
#               répertoire hors ligne, volume occupé et topics les plus
#               volumineux
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_kafka_repertoires.sh [-b <valeur>] [-d <valeur>]
#               [-F <valeur>] [-w <n>] [-c <n>] [-n <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un courtier à plusieurs disques continue de tourner quand l'un d'eux lâche :
# seules les partitions qu'il portait disparaissent. Et un courtier dont le
# disque se remplit s'arrête d'un coup. La sonde nomme les topics qui occupent
# la place ; l'outil de Kafka ne donne pas l'espace libre, à surveiller sur
# chaque courtier avec une sonde de disque.
#
# Contrôles :
#   - répertoire hors ligne ou en erreur → CRITICAL
#   - volume d'un répertoire ≥ -w / -c Go (facultatif)
#   - moins de -n courtiers (facultatif) → CRITICAL
#   - aucune réponse → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_kafka_repertoires]=/usr/lib/nagios/plugins/check_kafka_repertoires.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

courtiers="localhost:9092"
repertoire=""
configuration=""
volume_warning=""
volume_critical=""
minimum=0
delai=45

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -b  Liste de courtiers (défaut localhost:9092)
  -d  Répertoire des scripts Kafka s'ils ne sont pas dans le PATH
  -F  Fichier de propriétés du client (--command-config), pour une grappe
      protégée
  -w  Volume d'un répertoire avant WARNING, en Go (facultatif)
  -c  Volume d'un répertoire avant CRITICAL, en Go (facultatif)
  -n  Nombre de courtiers attendu (défaut 0 : pas de contrôle)
  -t  Délai maximum en secondes (défaut 45)
AIDE
}

while getopts "b:d:F:w:c:n:t:h" opt; do
    case $opt in
        b) courtiers="$OPTARG" ;;
        d) repertoire="$OPTARG" ;;
        F) configuration="$OPTARG" ;;
        w) volume_warning="$OPTARG" ;;
        c) volume_critical="$OPTARG" ;;
        n) minimum="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in volume_warning volume_critical minimum delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in timeout jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Kafka répertoires"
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

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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

outil=""
for candidat in "${repertoire:+${repertoire%/}/}kafka-log-dirs.sh" "${repertoire:+${repertoire%/}/}kafka-log-dirs" /opt/kafka/bin/kafka-log-dirs.sh; do
    outil=$(command -v "$candidat" 2>/dev/null) && break
done
[[ -z "$outil" ]] && { echo "UNKNOWN - ${prefixe} : kafka-log-dirs.sh introuvable (option -d)"; exit $UNKNOWN; }
commande=(timeout "$delai" "$outil" --bootstrap-server "$courtiers" --describe)
[[ -n "$configuration" ]] && commande+=(--command-config "$configuration")
sortie=$("${commande[@]}" 2>&1)
retour=$?
(( retour == 124 )) && { echo "CRITICAL - ${prefixe} : aucune réponse de ${courtiers} en ${delai} s"; exit $CRITICAL; }
donnees=$(grep -m1 '^{' <<< "$sortie")
if ! jq -e '.brokers' <<< "$donnees" >/dev/null 2>&1; then
    echo "CRITICAL - ${prefixe} : répertoires illisibles ($(grep -m1 -E 'Exception|Error|error' <<< "$sortie" | tr '|' '/' | cut -c1-160))"
    exit $CRITICAL
fi
total=0; volume=0
while IFS="$SEP" read -r courtier chemin erreur occupe; do
    [[ -z "$courtier" ]] && continue
    total=$((total + 1)); volume=$((volume + occupe))
    if [[ -n "$erreur" ]]; then signaler $CRITICAL "courtier ${courtier} : ${chemin} hors ligne (${erreur})"; continue; fi
    comparer "$((occupe / 1073741824))" "$volume_warning" "$volume_critical" "courtier ${courtier} : $(octets "$occupe") dans ${chemin}"
done < <(jq -r '.brokers[] | .broker as $b | .logDirs[]? | [$b, .logDir, .error // "", ([.partitions[]?.size] | add // 0)] | map(tostring) | join("\u001f")' <<< "$donnees")
nb_courtiers=$(jq '[.brokers[].broker] | unique | length' <<< "$donnees")
(( nb_courtiers < ${minimum%.*} )) && signaler $CRITICAL "${nb_courtiers} courtier(s), ${minimum} attendu(s)"
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun répertoire décrit"; exit $UNKNOWN; }
gros=""
while IFS="$SEP" read -r topic octets_topic; do
    [[ -n "$topic" ]] && gros+="${gros:+, }${topic} $(octets "$octets_topic")"
done < <(jq -r '[.brokers[].logDirs[]?.partitions[]? | {t: (.partition | sub("-[0-9]+$"; "")), s: .size}] | group_by(.t) | map({t: .[0].t, s: (map(.s) | add)}) | sort_by(-.s) | .[:3][] | select(.s > 0) | [.t, (.s | tostring)] | join("\u001f")' <<< "$donnees")
mesure courtiers "$nb_courtiers"
mesure repertoires "$total"
mesure volume "$volume" B
conclure "${nb_courtiers} courtier(s), ${total} répertoire(s) en ligne, $(octets "$volume") de données${gros:+ (${gros})}"
