#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_beanstalkd.sh
# Description : Supervise un serveur de files beanstalkd : tâches en attente,
#               enterrées, et file sans exécuteur
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_beanstalkd.sh <ip> [-p <n>] [-w <n>] [-c <n>] [-e <n>]
#               [-x <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une tâche enterrée (buried) l'est après un échec : beanstalkd la garde pour
# toujours et ne la représente plus à personne, sans rien journaliser.
#
# Contrôles :
#   - injoignable, ou réponse étrangère à beanstalkd → CRITICAL
#   - tâches prêtes dans un tube ≥ -w / -c (défaut 1000 / 10000)
#   - tâches enterrées dans un tube ≥ -e (défaut 1) → WARNING
#   - tube contenant des tâches sans aucun exécuteur → WARNING
#   - serveur en cours d'arrêt (draining) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_beanstalkd.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_beanstalkd.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=11300
attente_warning=1000
attente_critical=10000
enterrees=1
exclusion=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur beanstalkd (premier argument)
  -p  Port (défaut 11300)
  -w  Tâches prêtes dans un tube avant WARNING (défaut 1000)
  -c  Tâches prêtes dans un tube avant CRITICAL (défaut 10000)
  -e  Tâches enterrées dans un tube avant WARNING (défaut 1)
  -x  Expression régulière des tubes à ignorer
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
        e) enterrees="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port attente_warning attente_critical enterrees delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in timeout awk; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="beanstalkd ${hote}"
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

# Envoie des commandes et range toute la réponse dans la variable nommée $1
demander() {
    local recu
    recu=$( { printf '%s\r\n' "${@:2}" quit; } | timeout "$delai" bash -c 'exec 3<>"/dev/tcp/$0/$1" || exit 9; cat >&3; cat <&3' "$hote" "$port" 2>/dev/null) || {
        echo "CRITICAL - ${prefixe} : port ${port} injoignable ou muet"; exit $CRITICAL; }
    printf -v "$1" '%s' "${recu//$'\r'/}"
}
demander reponse stats list-tubes
valeur() { awk -v c="$1:" '$1 == c { gsub(/"/, "", $2); print $2; exit }' <<< "$2"; }
version=$(valeur version "$reponse")
[[ -z "$version" ]] && { echo "CRITICAL - ${prefixe} : la réponse n'est pas celle de beanstalkd"; exit $CRITICAL; }
[[ "$(valeur draining "$reponse")" == "true" ]] && signaler $WARNING "serveur en cours d'arrêt, nouvelles tâches refusées"
mapfile -t tubes < <(awk '/^- / { print $2 }' <<< "$reponse")
commandes=()
for tube in "${tubes[@]}"; do commandes+=("stats-tube ${tube//\"/}"); done
demander details "${commandes[@]}"
total=0; pretes_total=0; enterrees_total=0
while IFS="$SEP" read -r tube pretes en_terre executeurs; do
    [[ -z "$tube" ]] && continue
    [[ -n "$exclusion" && "$tube" =~ $exclusion ]] && continue
    total=$((total + 1)); pretes_total=$((pretes_total + pretes)); enterrees_total=$((enterrees_total + en_terre))
    comparer "$pretes" "$attente_warning" "$attente_critical" "tube ${tube} : ${pretes} tâches en attente"
    comparer "$en_terre" "$enterrees" "" "tube ${tube} : ${en_terre} tâche(s) enterrée(s) après échec"
    (( pretes > 0 && executeurs == 0 )) && signaler $WARNING "tube ${tube} : ${pretes} tâche(s) et aucun exécuteur"
done < <(awk -v sep="$SEP" '
    $1 == "name:" { nom = $2; gsub(/"/, "", nom) }
    $1 == "current-jobs-ready:" { p = $2 }
    $1 == "current-jobs-buried:" { b = $2 }
    $1 == "current-watching:" { print nom sep p sep b sep $2 }' <<< "$details")
mesure tubes "$total"
mesure taches_pretes "$pretes_total"
mesure taches_enterrees "$enterrees_total" "" "$enterrees"
mesure executeurs "$(valeur current-workers "$reponse")"
conclure "version ${version}, ${total} tube(s), ${pretes_total} tâche(s) en attente, aucune enterrée au-delà du seuil"
