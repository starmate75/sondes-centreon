#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_gearman.sh
# Description : Supervise un serveur de tâches Gearman : fonctions sans
#               exécuteur et tâches accumulées
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_gearman.sh <ip> [-p <n>] [-w <n>] [-c <n>]
#               [-e <valeur>] [-x <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Gearman relie des applications à des exécuteurs sans rien stocker d'autre que
# la file. Quand le dernier exécuteur d'une fonction s'en va, les demandes
# s'empilent et l'appelant attend.
#
# Contrôles :
#   - injoignable, ou réponse étrangère à Gearman → CRITICAL
#   - fonction avec des tâches et aucun exécuteur → CRITICAL
#   - fonction exigée (-e) sans exécuteur → CRITICAL
#   - tâches en attente d'une fonction ≥ -w / -c (défaut 100 / 1000)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_gearman.sh 192.0.2.10
#
#   Fonctions indispensables :
#   ./check_gearman.sh 192.0.2.10 -e envoi_courriel,export_pdf
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_gearman.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
port=4730
attente_warning=100
attente_critical=1000
exigees=""
exclusion=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Gearman (premier argument)
  -p  Port (défaut 4730)
  -w  Tâches en attente d'une fonction avant WARNING (défaut 100)
  -c  Tâches en attente d'une fonction avant CRITICAL (défaut 1000)
  -e  Fonctions qui doivent avoir un exécuteur, séparées par des virgules
  -x  Expression régulière des fonctions à ignorer
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:w:c:e:x:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        w) attente_warning="$OPTARG" ;;
        c) attente_critical="$OPTARG" ;;
        e) exigees="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port attente_warning attente_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in timeout awk; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Gearman ${hote}"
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

# Le serveur garde la connexion ouverte : lire jusqu'au point qui termine la liste
reponse=$(timeout "$delai" bash -c 'exec 3<>"/dev/tcp/$0/$1" || exit 9
    printf "version\nstatus\n" >&3
    while IFS= read -r ligne <&3; do printf "%s\n" "$ligne"; [[ "${ligne%$'"'\\r'"'}" == "." ]] && exit 0; done; exit 8' "$hote" "$port" 2>/dev/null)
(( $? == 9 )) && { echo "CRITICAL - ${prefixe} : port ${port} injoignable"; exit $CRITICAL; }
reponse=${reponse//$'\r'/}
version=$(sed -n 's/^OK //p;1q' <<< "$reponse")
[[ -z "$version" || "$reponse" != *$'\n.' ]] && { echo "CRITICAL - ${prefixe} : la réponse n'est pas celle de Gearman, ou incomplète"; exit $CRITICAL; }
total=0; attente_totale=0; executeurs_total=0; servies=" "
while IFS=$'\t' read -r fonction file en_cours executeurs; do
    [[ -z "$executeurs" ]] && continue
    (( executeurs > 0 )) && servies+="${fonction} "
    [[ -n "$exclusion" && "$fonction" =~ $exclusion ]] && continue
    total=$((total + 1)); attente=$((file - en_cours))
    attente_totale=$((attente_totale + attente)); executeurs_total=$((executeurs_total + executeurs))
    (( file > 0 && executeurs == 0 )) && signaler $CRITICAL "fonction ${fonction} : ${file} tâche(s) et aucun exécuteur"
    comparer "$attente" "$attente_warning" "$attente_critical" "fonction ${fonction} : ${attente} tâches en attente"
done <<< "$reponse"
IFS=',' read -r -a liste <<< "$exigees"
for fonction in "${liste[@]}"; do
    [[ "$servies" == *" ${fonction} "* ]] || signaler $CRITICAL "fonction ${fonction} sans exécuteur"
done
mesure fonctions "$total"
mesure taches_en_attente "$attente_totale" "" "$attente_warning" "$attente_critical"
mesure executeurs "$executeurs_total"
conclure "version ${version}, ${total} fonction(s), ${executeurs_total} exécuteur(s), ${attente_totale} tâche(s) en attente"
