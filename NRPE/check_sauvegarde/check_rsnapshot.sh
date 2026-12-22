#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rsnapshot.sh
# Description : Vérifie les sauvegardes rsnapshot : dernier passage de chaque
#               niveau, erreurs au journal, verrou oublié et rotation complète
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_rsnapshot.sh [-f <valeur>] [-w <n>] [-c <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# rsnapshot sort en erreur, cron envoie un courriel à root, et l'histoire
# s'arrête là. Une seule source inaccessible suffit à marquer tout le passage
# en erreur, alors que les autres sont sauvegardées ; le journal dit laquelle.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - dernière copie du premier niveau plus vieille que -w / -c heures (défaut
#     26 / 50), ou absente → CRITICAL
#   - dernier passage en erreur → CRITICAL ; en avertissement → WARNING
#   - verrou laissé par un processus disparu → CRITICAL : plus aucun passage ne
#     se fera
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Sauvegarde horaire :
#   ./check_rsnapshot.sh -w 3 -c 7
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_rsnapshot]=/usr/bin/sudo /usr/lib/nagios/plugins/check_rsnapshot.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

configuration="/etc/rsnapshot.conf"
seuil_warning=26
seuil_critical=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -f  Fichier de configuration (défaut /etc/rsnapshot.conf)
  -w  Âge du niveau le plus fréquent avant WARNING, en heures (défaut 26)
  -c  Âge du niveau le plus fréquent avant CRITICAL, en heures (défaut 50)
AIDE
}

while getopts "f:w:c:h" opt; do
    case $opt in
        f) configuration="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="rsnapshot"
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

exiger_root
[[ -r "$configuration" ]] || { echo "UNKNOWN - ${prefixe} : ${configuration} introuvable"; exit $UNKNOWN; }
lire() { awk -F'\t+' -v k="$1" '$1 == k { print $2; exit }' "$configuration"; }
racine=$(lire snapshot_root); journal=$(lire logfile); verrou=$(lire lockfile)
mapfile -t niveaux < <(awk -F'\t+' '$1 == "retain" || $1 == "interval" { print $2 "\t" $3 }' "$configuration")
[[ -n "$racine" && ${#niveaux[@]} -gt 0 ]] || { echo "UNKNOWN - ${prefixe} : snapshot_root ou retain absent de ${configuration}"; exit $UNKNOWN; }
[[ -d "$racine" ]] || { signaler $CRITICAL "${racine} absent : disque de sauvegarde non monté ?"; conclure ""; }
IFS=$'\t' read -r premier _ <<< "${niveaux[0]}"; copies=0; age_h=0
if [[ -d "${racine%/}/${premier}.0" ]]; then
    age_h=$(( ($(date +%s) - $(stat -c %Y "${racine%/}/${premier}.0")) / 3600 ))
    comparer "$age_h" "$seuil_warning" "$seuil_critical" "dernière copie ${premier} il y a $(duree $((age_h * 3600)))"
else signaler $CRITICAL "aucune copie ${premier}"; fi
resume=""
for n in "${niveaux[@]}"; do
    IFS=$'\t' read -r nom garde <<< "$n"; presentes=$(find "${racine%/}" -maxdepth 1 -type d -name "${nom}.[0-9]*" | wc -l)
    copies=$((copies + presentes)); resume+="${resume:+, }${nom} ${presentes}/${garde}"
done
if [[ -r "$journal" ]]; then
    fin=$(grep -E ': (completed|ERROR|WARNING)' "$journal" | grep -vE ': ERROR: Lockfile' | tail -n 1 | cut -c1-220)
    if [[ "$fin" == *"but with some errors"* || "$fin" == *": ERROR:"* ]]; then
        # Le motif précis précède la conclusion, au milieu de lignes de décoration
        motif=$(tail -n 40 "$journal" | sed -nE 's/^\[[^]]*\] .*: ERROR: //p' | grep -vE '^-+$|completed, but|can not continue|have spaces where' | tail -n 1)
        signaler $CRITICAL "dernier passage en erreur : ${motif:0:140}"
    elif [[ "$fin" == *"with some warnings"* ]]; then signaler $WARNING "dernier passage avec avertissement"; fi
fi
if [[ -s "$verrou" ]]; then
    pid=$(head -n 1 "$verrou" | tr -cd 0-9)
    [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null && signaler $CRITICAL "verrou ${verrou} laissé par un processus disparu (${pid})"
fi
mesure copies "$copies"
mesure age_derniere "$age_h" "h" "$seuil_warning" "$seuil_critical"
conclure "dernière copie ${premier} il y a ${age_h} h, ${copies} copies (${resume})"
