#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_processus.sh
# Description : Surveille les processus des conteneurs Docker : zombies jamais
#               ramassés et nombre de tâches proche de la limite du conteneur
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_docker_processus.sh [-E <valeur>] [-w <n>] [-c <n>]
#               [-p <n>] [-P <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le premier processus d'un conteneur doit ramasser ses enfants morts. Une
# application qui n'est pas prévue pour ce rôle accumule des zombies jusqu'à
# épuiser les numéros de processus, parfois ceux de l'hôte entier. Remède :
# docker run --init, ou init: true dans Compose.
#
# Droits : groupe docker, ou exécution par sudo
#
# Contrôles :
#   - zombies d'un conteneur ≥ -w / -c (défaut 10 / 500)
#   - tâches (processus et threads) ≥ -p / -P de la limite de l'hôte ou du
#     conteneur (défaut 80 / 95 %)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Ignorer les conteneurs de construction :
#   ./check_docker_processus.sh -E '^runner-'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_docker_processus]=/usr/lib/nagios/plugins/check_docker_processus.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

exclusion=""
zombies_warning=10
zombies_critical=500
part_warning=80
part_critical=95
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -E  Expression régulière des conteneurs à ignorer
  -w  Zombies d'un conteneur avant WARNING (défaut 10)
  -c  Zombies d'un conteneur avant CRITICAL (défaut 500)
  -p  Tâches d'un conteneur avant WARNING, en % de sa limite (défaut 80)
  -P  Tâches d'un conteneur avant CRITICAL, en % de sa limite (défaut 95)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "E:w:c:p:P:t:h" opt; do
    case $opt in
        E) exclusion="$OPTARG" ;;
        w) zombies_warning="$OPTARG" ;;
        c) zombies_critical="$OPTARG" ;;
        p) part_warning="$OPTARG" ;;
        P) part_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in zombies_warning zombies_critical part_warning part_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in docker jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Processus Docker"
etat=$OK
problemes=()
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Interroge le démon Docker et range la réponse dans la variable nommée $1 ;
# ensuite : arguments de docker. Appelée hors sous-shell pour que ses exit
# terminent la sonde
lire_docker() {
    local contenu_lu retour_lu
    contenu_lu=$(timeout "$delai" docker "${@:2}" 2>&1)
    retour_lu=$?
    if (( retour_lu == 0 )); then
        printf -v "$1" '%s' "$contenu_lu"
        return 0
    fi
    (( retour_lu == 124 )) && { echo "CRITICAL - ${prefixe} : démon Docker sans réponse en ${delai} s"; exit $CRITICAL; }
    contenu_lu=$(tail -1 <<< "$contenu_lu" | tr '|' '/' | cut -c1-160)
    case $contenu_lu in
        *"permission denied"*) echo "UNKNOWN - ${prefixe} : $(id -un) n'a pas accès au démon Docker (groupe docker ou sudo)"; exit $UNKNOWN ;;
        *"annot connect"*|*"failed to connect"*) echo "CRITICAL - ${prefixe} : démon Docker arrêté ou injoignable"; exit $CRITICAL ;;
    esac
    echo "UNKNOWN - ${prefixe} : docker $2 a échoué (${contenu_lu})"
    exit $UNKNOWN
}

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

lire_docker identifiants ps -q --no-trunc
[[ -z "$identifiants" ]] && conclure "aucun conteneur en marche"
mapfile -t liste <<< "$identifiants"
lire_docker conteneurs inspect "${liste[@]}"
# Un zombie n'apparaît plus dans cgroup.procs : il faut partir de /proc, où son
# groupe d'origine reste lisible. Le nom du processus peut contenir des espaces
groupes_zombies=$(cat /proc/[0-9]*/stat 2>/dev/null | sed -n 's/^\([0-9]*\) (.*) Z .*/\1/p' | while read -r numero; do
    cat "/proc/${numero}/cgroup" 2>/dev/null
done | grep -E '^0::|:pids:')
total=0; zombies_total=0; taches_total=0; illisibles=0
while IFS="$SEP" read -r nom pid; do
    [[ -z "$nom" || "$pid" == "0" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    chemin=$(awk -F: '$1 == 0 { print $3 }' "/proc/${pid}/cgroup" 2>/dev/null)
    racine="/sys/fs/cgroup${chemin}"
    if [[ -z "$chemin" || ! -r "${racine}/pids.current" ]]; then
        # Hôte encore en cgroup v1
        chemin=$(awk -F: '$2 == "pids" { print $3 }' "/proc/${pid}/cgroup" 2>/dev/null)
        racine="/sys/fs/cgroup/pids${chemin}"
        [[ -n "$chemin" && -r "${racine}/pids.current" ]] || { illisibles=$((illisibles + 1)); continue; }
    fi
    total=$((total + 1))
    taches=$(< "${racine}/pids.current"); limite=$(< "${racine}/pids.max")
    taches_total=$((taches_total + taches))
    [[ "$limite" == "max" ]] || comparer "$((taches * 100 / limite))" "$part_warning" "$part_critical" "${nom} : ${taches} tâche(s) sur ${limite} permises"
    zombies=$(grep -cE "^[0-9:a-z,=]*${chemin}(/| \(deleted\)|\$)" <<< "$groupes_zombies")
    zombies_total=$((zombies_total + zombies))
    comparer "$zombies" "$zombies_warning" "$zombies_critical" "${nom} : ${zombies} zombie(s)"
done < <(jq -r '.[] | [(.Name | ltrimstr("/")), .State.Pid] | map(tostring) | join("\u001f")' <<< "$conteneurs")
wait $! || lecture_ratee
(( illisibles > 0 )) && signaler $UNKNOWN "${illisibles} conteneur(s) illisible(s) dans /sys/fs/cgroup"
mesure conteneurs "$total"
mesure taches "$taches_total"
mesure zombies "$zombies_total" "" "$zombies_warning" "$zombies_critical"
conclure "${total} conteneur(s), ${taches_total} tâche(s), ${zombies_total} zombie(s)"
