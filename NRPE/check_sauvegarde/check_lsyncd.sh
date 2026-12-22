#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_lsyncd.sh
# Description : Vérifie que lsyncd réplique vraiment : démon, fichier d'état,
#               événements en attente et répertoires surveillés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_lsyncd.sh [-s <valeur>] [-w <n>] [-c <n>] [-a <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# lsyncd s'arrête quand la limite inotify est atteinte, ou continue sans rien
# envoyer quand la destination refuse la connexion. Le fichier d'état, à
# activer par statusFile et statusInterval, montre la file d'attente. Sur
# Debian, sa configuration n'existe pas à l'installation, et le service paraît
# pourtant actif.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - aucun processus lsyncd → CRITICAL
#   - fichier d'état absent → UNKNOWN ; plus vieux que -a minutes (défaut 10) →
#     CRITICAL
#   - événements en attente ≥ -w / -c (défaut 100 / 1000)
#   - aucun répertoire surveillé → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Fichier d'état ailleurs :
#   ./check_lsyncd.sh -s /run/lsyncd.status -w 500
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_lsyncd]=/usr/bin/sudo /usr/lib/nagios/plugins/check_lsyncd.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

etat_fichier="/var/log/lsyncd/lsyncd.status"
seuil_warning=100
seuil_critical=1000
age=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -s  Fichier d'état, réglage statusFile (défaut /var/log/lsyncd/lsyncd.status)
  -w  Événements en attente avant WARNING (défaut 100)
  -c  Événements en attente avant CRITICAL (défaut 1000)
  -a  Âge maximum du fichier d'état, en minutes (défaut 10)
AIDE
}

while getopts "s:w:c:a:h" opt; do
    case $opt in
        s) etat_fichier="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        a) age="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical age; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="lsyncd"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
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

exiger_root
pgrep -x lsyncd >/dev/null || { signaler $CRITICAL "aucun processus lsyncd : plus de réplication"; conclure ""; }
[[ -r "$etat_fichier" ]] || { echo "UNKNOWN - ${prefixe} : ${etat_fichier} absent (régler statusFile et statusInterval)"; exit $UNKNOWN; }
age_m=$(( ($(date +%s) - $(stat -c %Y "$etat_fichier")) / 60 ))
(( age_m >= ${age%.*} )) && signaler $CRITICAL "fichier d'état figé depuis ${age_m} min"
attente=$(sed -nE 's/^There are ([0-9]+) delays.*/\1/p' "$etat_fichier" | awk '{ s += $1 } END { print s + 0 }')
sources=$(grep -cE '^Sync[0-9]+ source=' "$etat_fichier"); surveilles=$(awk '/^Inotify watching [0-9]+ director/ { s += $3 } END { print s + 0 }' "$etat_fichier")
(( surveilles > 0 )) || signaler $CRITICAL "aucun répertoire surveillé"
comparer "$attente" "$seuil_warning" "$seuil_critical" "${attente} événement(s) en attente"
erreur=$(journalctl -u lsyncd --since '-1 hour' -o cat --no-pager 2>/dev/null | grep -E 'Error:|failed|Connection refused|unreachable' | tail -n 1 | cut -c1-140)
[[ -n "$erreur" ]] && signaler $WARNING "erreur récente : ${erreur}"
mesure evenements_en_attente "$attente" "" "$seuil_warning" "$seuil_critical"
mesure repertoires_surveilles "$surveilles"
conclure "${sources} réplication(s), ${surveilles} répertoire(s) surveillé(s), ${attente} événement(s) en attente"
