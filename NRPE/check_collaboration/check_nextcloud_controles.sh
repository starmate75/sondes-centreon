#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nextcloud_controles.sh
# Description : Rejoue les contrôles d'installation de Nextcloud (page « Vue
#               d'ensemble ») et vérifie que ses tâches de fond s'exécutent
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_nextcloud_controles.sh [-r <valeur>] [-u <valeur>]
#               [-x <valeur>] [-m <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Les avertissements de la page d'administration ne sont vus que par celui qui
# l'ouvre. Et quand la tâche cron s'arrête, rien ne le montre : plus de
# notifications, plus de vidage de corbeille, plus d'aperçus. Version 28 au
# moins (occ setupchecks).
#
# Autoriser la commande : centreon-engine ALL=(www-data) NOPASSWD: /usr/bin/php
# /var/www/nextcloud/occ *
#
# Contrôles :
#   - contrôle en erreur → CRITICAL ; en avertissement → WARNING
#   - dernière tâche de fond il y a ≥ -m minutes (défaut 60) → CRITICAL, moitié
#     de ce délai → WARNING
#   - occ inutilisable → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_nextcloud_controles]=/usr/lib/nagios/plugins/check_nextcloud_controles.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

repertoire="/var/www/nextcloud"
utilisateur="www-data"
exclusion=""
taches=60
delai=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -r  Répertoire d'installation (défaut /var/www/nextcloud)
  -u  Compte du serveur web, propriétaire des fichiers (défaut www-data ;
      apache sur RHEL)
  -x  Expression régulière des contrôles à ignorer, sur leur nom ou leur classe
  -m  Ancienneté de la dernière tâche de fond avant CRITICAL, en minutes
      (défaut 60 ; WARNING à la moitié)
  -t  Délai maximum en secondes (défaut 50)
AIDE
}

while getopts "r:u:x:m:t:h" opt; do
    case $opt in
        r) repertoire="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        m) taches="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in taches delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in jq timeout php; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Nextcloud contrôles"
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

[[ -f "${repertoire}/occ" ]] || { echo "UNKNOWN - ${prefixe} : ${repertoire}/occ introuvable ou illisible (option -r)"; exit $UNKNOWN; }
php=$(command -v php)
prefixe_occ=()
[[ "$(id -un)" == "$utilisateur" ]] || prefixe_occ=(sudo -n -u "$utilisateur")
occ() { timeout "$delai" "${prefixe_occ[@]}" "$php" "${repertoire}/occ" "$@" 2>&1; }
sortie=$(occ setupchecks --output=json)
donnees=$(grep -m1 '^{' <<< "$sortie")
jq -e 'type == "object"' <<< "$donnees" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : contrôles illisibles ($(grep -m1 . <<< "$sortie" | tr '|' '/' | cut -c1-140))"; exit $UNKNOWN; }
total=0; erreurs=0; avertissements=0
while IFS="$SEP" read -r classe nom severite texte; do
    [[ -z "$classe" ]] && continue
    [[ -n "$exclusion" && ( "$nom" =~ $exclusion || "$classe" =~ $exclusion ) ]] && continue
    total=$((total + 1))
    case $severite in
        error) erreurs=$((erreurs + 1)); signaler $CRITICAL "${nom} : ${texte}" ;;
        warning) avertissements=$((avertissements + 1)); signaler $WARNING "${nom} : ${texte}" ;;
    esac
done < <(jq -r '.[] | to_entries[] | [(.key | split("\\") | last), .value.name, .value.severity, (.value.description // "" | gsub("[\n\r]"; " ") | gsub(" *\\{[a-zA-Z]+\\}"; "") | if length > 110 then .[0:110] + "…" else . end)] | map(tostring) | join("\u001f")' <<< "$donnees")
derniere=$(occ config:app:get core lastcron | tail -1)
if [[ "$derniere" =~ ^[0-9]+$ ]]; then
    age=$(( $(date +%s) - derniere ))
    comparer "$((age / 60))" "$((${taches%.*} / 2))" "$taches" "dernière tâche de fond il y a $(duree "$age")"
    mesure derniere_tache "$age" s "$((${taches%.*} * 30))" "$((${taches%.*} * 60))"
    texte="dernière tâche de fond il y a $(duree "$age")"
else
    signaler $CRITICAL "aucune tâche de fond jamais exécutée"
fi
mesure controles "$total"
mesure erreurs "$erreurs" "" "" 1
mesure avertissements "$avertissements" "" 1
conclure "${total} contrôle(s) sans avertissement, ${texte}"
