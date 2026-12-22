#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_backuppc.sh
# Description : Surveille un serveur BackupPC : âge de la dernière sauvegarde
#               de chaque machine, sauvegardes partielles et erreurs de
#               transfert
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_backuppc.sh [-C <valeur>] [-D <valeur>] [-w <n>]
#               [-c <n>] [-F <n>] [-E <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une sauvegarde « partial » est une complète interrompue. BackupPC la montre
# dans la même colonne que les autres, et une machine peut en rester là des
# semaines. La sonde lit directement les fichiers du serveur, version 3 ou 4.
#
# Droits : root, donc sudo dans la commande NRPE ; ou le compte backuppc
#
# Contrôles :
#   - dernière sauvegarde (complète ou incrémentale) plus vieille que -w / -c
#     heures (défaut 30 / 74), ou aucune → CRITICAL
#   - dernière complète plus vieille que -F jours (défaut 10) → WARNING
#   - serveur arrêté → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Complètes mensuelles :
#   ./check_backuppc.sh -F 35
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_backuppc]=/usr/bin/sudo /usr/lib/nagios/plugins/check_backuppc.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hotes="/etc/backuppc/hosts"
donnees="/var/lib/backuppc"
seuil_warning=30
seuil_critical=74
complete=10
exclusion=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -C  Liste des machines (défaut /etc/backuppc/hosts ; /etc/BackupPC/hosts sur
      RHEL)
  -D  Répertoire des données (défaut /var/lib/backuppc)
  -w  Âge de la dernière sauvegarde avant WARNING, en heures (défaut 30)
  -c  Âge de la dernière sauvegarde avant CRITICAL, en heures (défaut 74)
  -F  Âge de la dernière complète avant WARNING, en jours (défaut 10)
  -E  Expression régulière des machines à ignorer
AIDE
}

while getopts "C:D:w:c:F:E:h" opt; do
    case $opt in
        C) hotes="$OPTARG" ;;
        D) donnees="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        F) complete="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical complete; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="BackupPC"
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
[[ -r "$hotes" ]] || hotes=/etc/BackupPC/hosts
[[ -r "$hotes" && -d "${donnees}/pc" && -x "${donnees}/pc" ]] || { echo "UNKNOWN - ${prefixe} : liste des machines ou données illisibles par $(id -un)"; exit $UNKNOWN; }
pgrep -x BackupPC >/dev/null || signaler $CRITICAL "serveur BackupPC arrêté"
total=0; doyen=0; erreurs=0; maintenant=$(date +%s)
while read -r nom _; do
    [[ -z "$nom" || "$nom" == \#* || "$nom" == "host" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); f="${donnees}/pc/${nom,,}/backups"; [[ -e "$f" ]] || f="${donnees}/pc/${nom}/backups"
    # Colonnes : numéro, genre, début, fin, …, la 13e compte les erreurs de transfert
    IFS="$SEP" read -r derniere rates < <(awk -F'\t' -v s="$SEP" '$2 ~ /^(full|incr|active)$/ && $2 != "active" && $4 > m { m = $4; x = $13 } END { printf "%d%s%d\n", m, s, x }' "$f" 2>/dev/null)
    pleine=$(awk -F'\t' '$2 == "full" && $4 > m { m = $4 } END { printf "%d", m }' "$f" 2>/dev/null)
    partielle=$(awk -F'\t' -v d="${derniere:-0}" '$2 == "partial" && $3 > d { print 1; exit }' "$f" 2>/dev/null)
    if (( ${derniere:-0} == 0 )); then signaler $CRITICAL "${nom} : aucune sauvegarde achevée${partielle:+, seulement une partielle}"; continue; fi
    age_h=$(( (maintenant - derniere) / 3600 )); (( age_h > doyen )) && doyen=$age_h
    comparer "$age_h" "$seuil_warning" "$seuil_critical" "${nom} : dernière sauvegarde il y a $(duree $((age_h * 3600)))${partielle:+, la suivante interrompue}"
    age_c=$(( (maintenant - ${pleine:-0}) / 86400 )); comparer "$age_c" "$complete" "" "${nom} : dernière complète il y a ${age_c} j"
    erreurs=$((erreurs + ${rates:-0}))
done < "$hotes"
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucune machine déclarée"; exit $UNKNOWN; }
mesure machines "$total"
mesure age_maximal "$doyen" "h" "$seuil_warning" "$seuil_critical"
mesure erreurs_transfert "$erreurs"
conclure "${total} machine(s), la plus ancienne sauvegarde date de ${doyen} h, ${erreurs} fichier(s) en erreur"
