#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kafka_kraft.sh
# Description : Contrôle le quorum KRaft d'une grappe Kafka sans ZooKeeper :
#               meneur, retard des contrôleurs et contrôleurs muets
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_kafka_kraft.sh [-b <valeur>] [-d <valeur>]
#               [-F <valeur>] [-n <n>] [-w <n>] [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Depuis Kafka 4, les métadonnées ne sont plus dans ZooKeeper mais dans un
# quorum de contrôleurs. Avec trois contrôleurs, en perdre un ne se remarque
# pas ; en perdre un second fige la grappe : ni élection, ni création de topic.
#
# Contrôles :
#   - aucun meneur, ou quorum illisible → CRITICAL
#   - contrôleur sans nouvelles du meneur depuis ≥ -w / -c secondes (défaut 10
#     / 60)
#   - nombre de votants différent de -n (facultatif) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Grappe de trois contrôleurs :
#   ./check_kafka_kraft.sh -b kafka1:9092,kafka2:9092 -n 3
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_kafka_kraft]=/usr/lib/nagios/plugins/check_kafka_kraft.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

courtiers="localhost:9092"
repertoire=""
configuration=""
votants=0
retard_warning=10
retard_critical=60
delai=45

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -b  Liste de courtiers (défaut localhost:9092)
  -d  Répertoire des scripts Kafka s'ils ne sont pas dans le PATH
  -F  Fichier de propriétés du client (--command-config), pour une grappe
      protégée
  -n  Nombre de contrôleurs votants attendu (défaut 0 : pas de contrôle)
  -w  Silence d'un contrôleur avant WARNING, en secondes (défaut 10)
  -c  Silence d'un contrôleur avant CRITICAL, en secondes (défaut 60)
  -t  Délai maximum en secondes (défaut 45)
AIDE
}

while getopts "b:d:F:n:w:c:t:h" opt; do
    case $opt in
        b) courtiers="$OPTARG" ;;
        d) repertoire="$OPTARG" ;;
        F) configuration="$OPTARG" ;;
        n) votants="$OPTARG" ;;
        w) retard_warning="$OPTARG" ;;
        c) retard_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in votants retard_warning retard_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v timeout >/dev/null 2>&1 || { echo "UNKNOWN - timeout introuvable"; exit $UNKNOWN; }

prefixe="Kafka KRaft"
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
for candidat in "${repertoire:+${repertoire%/}/}kafka-metadata-quorum.sh" "${repertoire:+${repertoire%/}/}kafka-metadata-quorum" /opt/kafka/bin/kafka-metadata-quorum.sh; do
    outil=$(command -v "$candidat" 2>/dev/null) && break
done
[[ -z "$outil" ]] && { echo "UNKNOWN - ${prefixe} : kafka-metadata-quorum.sh introuvable (option -d)"; exit $UNKNOWN; }
commande=(timeout "$delai" "$outil" --bootstrap-server "$courtiers")
[[ -n "$configuration" ]] && commande+=(--command-config "$configuration")
# --replication donne, pour chaque nœud, l'horodatage de sa dernière copie complète
sortie=$("${commande[@]}" describe --replication 2>&1)
retour=$?
(( retour == 124 )) && { echo "CRITICAL - ${prefixe} : aucune réponse de ${courtiers} en ${delai} s"; exit $CRITICAL; }
if ! grep -q '^NodeId' <<< "$sortie"; then
    echo "CRITICAL - ${prefixe} : quorum illisible ($(grep -m1 -E 'Exception|Error|error' <<< "$sortie" | tr '|' '/' | cut -c1-160))"
    exit $CRITICAL
fi
maintenant=$(date +%s)
meneur=""; nb_votants=0; observateurs=0; pire=0
while IFS="$SEP" read -r noeud retard_offsets vu role; do
    case $role in
        Leader) meneur=$noeud; nb_votants=$((nb_votants + 1)); continue ;;
        Follower) nb_votants=$((nb_votants + 1)) ;;
        *) observateurs=$((observateurs + 1)) ;;
    esac
    if (( vu <= 0 )); then
        [[ "$role" == "Follower" ]] && signaler $CRITICAL "contrôleur ${noeud} jamais synchronisé"
        continue
    fi
    silence=$((maintenant - vu / 1000))
    (( silence < 0 )) && silence=0
    [[ "$role" == "Follower" ]] && (( silence > pire )) && pire=$silence
    texte="contrôleur"
    [[ "$role" != "Follower" ]] && texte="courtier"
    comparer "$silence" "$retard_warning" "$retard_critical" "${texte} ${noeud} en retard de ${silence} s (${retard_offsets} enregistrements)"
# Les colonnes dépendent de la version : elles sont repérées par leur titre
done < <(awk -v sep="$SEP" '
    $1 == "NodeId" { for (i = 1; i <= NF; i++) col[$i] = i; next }
    col["Status"] && NF >= col["Status"] { print $1 sep $(col["Lag"]) sep $(col["LastCaughtUpTimestamp"]) sep $(col["Status"]) }' <<< "$sortie")
[[ -z "$meneur" ]] && signaler $CRITICAL "aucun meneur"
(( ${votants%.*} > 0 && nb_votants != ${votants%.*} )) && signaler $WARNING "${nb_votants} contrôleur(s) votant(s), ${votants} attendu(s)"
mesure controleurs "$nb_votants"
mesure courtiers "$observateurs"
mesure retard_maximal "$pire" s "$retard_warning" "$retard_critical"
conclure "meneur ${meneur}, ${nb_votants} contrôleur(s) votant(s), ${observateurs} courtier(s) observateur(s), retard maximal ${pire} s"
