#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_exim_file.sh
# Description : Surveille la file d'attente d'un serveur de courrier Exim :
#               volume, âge du plus ancien message et messages gelés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_exim_file.sh [-S] [-w <n>] [-c <n>] [-a <n>] [-A <n>]
#               [-g <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exim gèle les messages qu'il ne sait ni livrer ni retourner à leur
# expéditeur, puis les oublie dans la file. Quelques-uns sont normaux ; un
# grand nombre trahit en général un compte piraté qui envoie du courrier
# indésirable.
#
# Avec -S, autoriser la commande : centreon-engine ALL=(root) NOPASSWD:
# /usr/sbin/exim -bpr, /usr/sbin/exim4 -bpr
#
# Contrôles :
#   - messages en file ≥ -w / -c (défaut 50 / 500)
#   - plus ancien message non gelé ≥ -a / -A heures (défaut 4 / 24)
#   - messages gelés ≥ -g (défaut 10) → WARNING
#   - démon Exim arrêté → CRITICAL ; file interdite de lecture → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_exim_file]=/usr/lib/nagios/plugins/check_exim_file.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

sudo=0
file_warning=50
file_critical=500
age_warning=4
age_critical=24
geles=10
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -S  Lancer exim par sudo
  -w  Messages en file avant WARNING (défaut 50)
  -c  Messages en file avant CRITICAL (défaut 500)
  -a  Âge du plus ancien message non gelé avant WARNING, en heures (défaut 4)
  -A  Âge du plus ancien message non gelé avant CRITICAL, en heures (défaut 24)
  -g  Messages gelés avant WARNING (défaut 10)
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "Sw:c:a:A:g:t:h" opt; do
    case $opt in
        S) sudo=1 ;;
        w) file_warning="$OPTARG" ;;
        c) file_critical="$OPTARG" ;;
        a) age_warning="$OPTARG" ;;
        A) age_critical="$OPTARG" ;;
        g) geles="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in file_warning file_critical age_warning age_critical geles delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in timeout awk pgrep; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Exim"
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

outil=$(PATH="$PATH:/usr/sbin" command -v exim4 || PATH="$PATH:/usr/sbin" command -v exim) || { echo "UNKNOWN - ${prefixe} : exim introuvable"; exit $UNKNOWN; }
commande=(timeout "$delai")
(( sudo == 1 )) && commande+=(sudo -n)
sortie=$("${commande[@]}" "$outil" -bpr 2>&1)
retour=$?
(( retour == 124 )) && { echo "UNKNOWN - ${prefixe} : aucune réponse en ${delai} s"; exit $UNKNOWN; }
if (( retour != 0 )); then
    echo "UNKNOWN - ${prefixe} : file illisible, essayer l'option -S ($(head -1 <<< "$sortie" | tr '|' '/' | cut -c1-120))"
    exit $UNKNOWN
fi
pgrep -x 'exim4?' >/dev/null || signaler $CRITICAL "démon arrêté, plus aucun envoi ni nouvel essai"
# Ligne d'en-tête : « 25m 2.9K 1xg0lB-000000000KP-2jQR <expéditeur> *** frozen *** », âge en m, h ou d
read -r total geles_nb plus_ancien < <(awk '
    $1 ~ /^[0-9]+[smhdw]$/ && $3 ~ /^[0-9A-Za-z]+-[0-9A-Za-z]+-[0-9A-Za-z]+$/ {
        n++
        if (/\*\*\* frozen \*\*\*/) { g++; next }
        u = substr($1, length($1)); v = $1 + 0
        v *= (u == "m") ? 60 : (u == "h") ? 3600 : (u == "d") ? 86400 : (u == "w") ? 604800 : 1
        if (v > p) p = v
    }
    END { print n + 0, g + 0, p + 0 }' <<< "$sortie")
comparer "$total" "$file_warning" "$file_critical" "${total} messages en file"
heures=$((plus_ancien / 3600))
if (( heures >= ${age_critical%.*} )); then signaler $CRITICAL "le plus ancien message attend depuis $(duree "$plus_ancien")"
elif (( heures >= ${age_warning%.*} )); then signaler $WARNING "le plus ancien message attend depuis $(duree "$plus_ancien")"; fi
comparer "$geles_nb" "$geles" "" "${geles_nb} messages gelés"
mesure file "$total" "" "$file_warning" "$file_critical"
mesure plus_ancien "$plus_ancien" s "$((${age_warning%.*} * 3600))" "$((${age_critical%.*} * 3600))"
mesure geles "$geles_nb" "" "$geles"
conclure "${total} message(s) en file, dont ${geles_nb} gelé(s), le plus ancien depuis $(duree "$plus_ancien")"
