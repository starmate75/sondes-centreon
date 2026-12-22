#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_mariabackup.sh
# Description : Vérifie une sauvegarde physique MariaDB ou MySQL (mariabackup,
#               XtraBackup) : achevée, récente, et chaîne incrémentale sans
#               rupture
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_mariabackup.sh [-d <valeur>] [-w <n>] [-c <n>] [-F <n>]
#               [-v] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une sauvegarde interrompue laisse un répertoire plein de fichiers, de la
# bonne taille, inutilisable. Seul le fichier de points de contrôle, écrit à la
# toute fin, prouve qu'elle est complète. Et une incrémentale dont le point de
# départ ne correspond à aucune autre ne se restaurera pas.
#
# Droits : root, donc sudo dans la commande NRPE ; ou un compte qui lit les
# sauvegardes
#
# Contrôles :
#   - dernière sauvegarde achevée plus vieille que -w / -c heures (défaut 26 /
#     50), ou aucune → CRITICAL
#   - répertoire le plus récent inachevé → CRITICAL, sauf si la sauvegarde
#     tourne
#   - incrémentale sans sa base → CRITICAL ; dernière complète plus vieille que
#     -F jours (défaut 8) → WARNING
#   - avec -v, version majeure différente du serveur → WARNING : restauration
#     impossible avec cette version
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Complète hebdomadaire, incrémentales quotidiennes :
#   ./check_mariabackup.sh -d /srv/sauvegardes/mariadb -F 9
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_mariabackup]=/usr/bin/sudo /usr/lib/nagios/plugins/check_mariabackup.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

repertoire=""
seuil_warning=26
seuil_critical=50
complete=8
versions=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Répertoire qui contient les sauvegardes, une par sous-répertoire
      (obligatoire)
  -w  Âge de la dernière sauvegarde avant WARNING, en heures (défaut 26)
  -c  Âge de la dernière sauvegarde avant CRITICAL, en heures (défaut 50)
  -F  Âge de la dernière complète avant WARNING, en jours (défaut 8)
  -v  Comparer aussi la version sauvegardée au serveur installé
AIDE
}

while getopts "d:w:c:F:vh" opt; do
    case $opt in
        d) repertoire="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        F) complete="$OPTARG" ;;
        v) versions=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical complete; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Mariabackup"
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

exiger_root
[[ -d "$repertoire" ]] || { echo "UNKNOWN - ${prefixe} : ${repertoire:-répertoire (-d)} introuvable"; exit $UNKNOWN; }
[[ -r "$repertoire" && -x "$repertoire" ]] || { echo "UNKNOWN - ${prefixe} : ${repertoire} illisible par $(id -un)"; exit $UNKNOWN; }
# Le nom du fichier de contrôle a changé avec MariaDB 11
releve=$(find "$repertoire" -mindepth 1 -maxdepth 3 -type f \( -name mariadb_backup_checkpoints -o -name xtrabackup_checkpoints \) 2>/dev/null | while IFS= read -r f; do
    awk -v t="$(stat -c %Y "$f")" -v d="$(dirname "$f")" -F' = ' '{ v[$1] = $2 } END { print t "\t" v["backup_type"] "\t" v["from_lsn"] "\t" v["to_lsn"] "\t" d }' "$f"
done | sort -n)
total=$(grep -c . <<< "$releve")
if (( total == 0 )); then signaler $CRITICAL "aucune sauvegarde achevée dans ${repertoire}"; conclure ""; fi
IFS=$'\t' read -r quand genre depuis _ chemin <<< "$(tail -n 1 <<< "$releve")"
age_h=$(( ($(date +%s) - quand) / 3600 ))
comparer "$age_h" "$seuil_warning" "$seuil_critical" "dernière sauvegarde achevée il y a $(duree $((age_h * 3600)))"
recent=$(find "$repertoire" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %p\n' | sort -rn | head -n 1 | cut -d' ' -f2-)
if [[ -n "$recent" && "$chemin" != "$recent"* ]] && [[ -z "$(find "$recent" -maxdepth 2 -name '*backup_checkpoints')" && -n "$(find "$recent" -maxdepth 2 -name 'ibdata*')" ]]; then
    pgrep -x 'mariabackup|mariadb-backup|xtrabackup' >/dev/null || signaler $CRITICAL "${recent##*/} : sauvegarde inachevée"
fi
rompues=$(awk -F'\t' '{ if ($2 == "incremental" && !($3 in fin)) print $5; fin[$4] = 1 }' <<< "$releve")
[[ -n "$rompues" ]] && signaler $CRITICAL "$(grep -c . <<< "$rompues") incrémentale(s) sans base : $(head -n 3 <<< "$rompues" | xargs -r -d '\n' -n1 basename | paste -sd, | sed 's/,/, /g')"
pleine=$(awk -F'\t' '$2 ~ /^(full-backuped|full-prepared|log-applied)$/ { t = $1 } END { print t }' <<< "$releve")
if [[ -z "$pleine" ]]; then signaler $CRITICAL "aucune sauvegarde complète"; age_c=0
else age_c=$(( ($(date +%s) - pleine) / 86400 )); comparer "$age_c" "$complete" "" "dernière complète il y a ${age_c} j"; fi
sauvee=$(cat "${chemin}/mariadb_backup_info" "${chemin}/xtrabackup_info" 2>/dev/null | sed -nE 's/^server_version = ([0-9]+\.[0-9]+).*/\1/p' | head -n 1)
if (( versions == 1 )); then
    installee=$( { mariadbd --version || mysqld --version; } 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -n 1)
    if [[ -z "$sauvee" || -z "$installee" ]]; then signaler $UNKNOWN "versions non comparables"
    elif [[ "$sauvee" != "$installee" ]]; then signaler $WARNING "sauvegarde d'un serveur ${sauvee}, version ${installee} installée"; fi
fi
taille=$(du -sk "$chemin" 2>/dev/null | cut -f1)
mesure sauvegardes "$total"
mesure age_derniere "$age_h" "h" "$seuil_warning" "$seuil_critical"
mesure age_complete "$age_c" "j" "$complete"
mesure taille_derniere "$((${taille:-0} / 1024))" "Mo"
conclure "${total} sauvegarde(s), la dernière ($([[ "$genre" == incremental ]] && echo incrémentale || echo complète)) il y a ${age_h} h, $(octets "$((${taille:-0} * 1024))")${sauvee:+, serveur ${sauvee}}"
