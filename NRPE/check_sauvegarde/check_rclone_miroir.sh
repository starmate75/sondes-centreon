#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rclone_miroir.sh
# Description : Compare un répertoire à sa copie dans le cloud avec rclone :
#               fichiers manquants, différents, et place occupée à destination
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_rclone_miroir.sh [-s <valeur>] [-d <valeur>]
#               [-f <valeur>] [-w <n>] [-c <n>] [-a <n>] [-m <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# rclone sync recopie aussi les suppressions : une source vide parce que son
# disque n'est pas monté, et le miroir est vidé à son tour. D'où le nombre
# minimal de fichiers. La comparaison porte sur la taille ; les sommes de
# contrôle, selon le fournisseur, obligeraient à tout relire.
#
# Droits : root, donc sudo dans la commande NRPE ; ou le compte dont la
# configuration rclone contient la destination
#
# Contrôles :
#   - fichiers manquants ou de taille différente ≥ -w / -c (défaut 1 / 100)
#   - moins de -m fichiers dans la source (défaut 1) → CRITICAL
#   - destination injoignable → UNKNOWN, avec le message de rclone
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Copie hors site, 1000 fichiers au moins :
#   ./check_rclone_miroir.sh -s /srv/donnees -d nuage:donnees -m 1000 -t 55
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_rclone_miroir]=/usr/bin/sudo /usr/lib/nagios/plugins/check_rclone_miroir.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

source=""
copie=""
configuration=""
seuil_warning=1
seuil_critical=100
age=24
minimum=1
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -s  Répertoire ou emplacement d'origine (obligatoire)
  -d  Destination rclone, par exemple nuage:sauvegardes (obligatoire)
  -f  Fichier de configuration rclone (défaut : celui du compte)
  -w  Fichiers manquants ou différents avant WARNING (défaut 1)
  -c  Fichiers manquants ou différents avant CRITICAL (défaut 100)
  -a  Ignorer les fichiers plus récents que tant d'heures, pas encore copiés
      (défaut 24)
  -m  Fichiers attendus dans la source : en dessous, CRITICAL (défaut 1)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "s:d:f:w:c:a:m:t:h" opt; do
    case $opt in
        s) source="$OPTARG" ;;
        d) copie="$OPTARG" ;;
        f) configuration="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        a) age="$OPTARG" ;;
        m) minimum="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical age minimum delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in rclone jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Miroir rclone"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
}

# Lance une commande et range sa sortie dans la variable nommée $1. Un échec
# termine la sonde en UNKNOWN, sauf code retour prévu dans codes_admis
executer() {
    local contenu_lu
    contenu_lu=$(timeout "$delai" "${@:2}" 2>"$journal_erreurs" </dev/null)
    code_retour=$?
    (( code_retour == 124 )) && { echo "UNKNOWN - ${prefixe} : $2 sans réponse en ${delai} s"; exit $UNKNOWN; }
    if [[ ! "$code_retour" =~ ^(${codes_admis:-0})$ ]]; then
        contenu_lu=$(grep -v '^ *$' "$journal_erreurs" | tail -1)
        [[ -z "$contenu_lu" ]] && contenu_lu="code retour ${code_retour}"
        echo "UNKNOWN - ${prefixe} : $2 a échoué ($(tr '|' '/' <<< "$contenu_lu" | cut -c1-160))"
        exit $UNKNOWN
    fi
    printf -v "$1" '%s' "$contenu_lu"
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
[[ -n "$source" && -n "$copie" ]] || { echo "UNKNOWN - ${prefixe} : préciser les deux emplacements avec -s et -d"; exit $UNKNOWN; }
options=(--retries 1 --low-level-retries 2 --contimeout 8s); [[ -n "$configuration" ]] && options+=(--config "$configuration")
executer taille rclone "${options[@]}" size --json "$source"
presents=$(jq -r '.count // 0' <<< "$taille" 2>/dev/null); octets_source=$(jq -r '.bytes // 0' <<< "$taille" 2>/dev/null)
LC_ALL=C awk -v a="${presents:-0}" -v b="$minimum" 'BEGIN { exit !(a < b) }' && signaler $CRITICAL "${presents:-0} fichier(s) dans la source pour ${minimum} attendu(s) : disque non monté ?"
# Code 1 : des différences existent, ou une vraie erreur ; le rapport combiné fait la part des choses
codes_admis="0|1"
executer rapport rclone "${options[@]}" check --size-only --one-way --min-age "${age}h" --combined - "$source" "$copie"
if (( code_retour == 1 )) && ! grep -qE '^[-+*!=] ' <<< "$rapport"; then echo "UNKNOWN - ${prefixe} : $(grep -E 'ERROR|CRITICAL|Failed' "$journal_erreurs" | head -n 1 | sed -E 's/^[0-9/]+ [0-9:]+ //' | cut -c1-160)"; exit $UNKNOWN; fi
manquants=$(grep -c '^+ ' <<< "$rapport"); differents=$(grep -c '^\* ' <<< "$rapport"); illisibles=$(grep -c '^! ' <<< "$rapport"); ecarts=$((manquants + differents + illisibles))
comparer "$ecarts" "$seuil_warning" "$seuil_critical" "${manquants} fichier(s) absent(s) de la copie, ${differents} différent(s), ${illisibles} illisible(s) : $(grep -E '^[+*!] ' <<< "$rapport" | head -n 3 | cut -c3- | paste -sd, | sed 's/,/, /g' | cut -c1-140)"
mesure fichiers_source "${presents:-0}"
mesure taille_source "$((octets_source / 1048576))" "Mo"
mesure ecarts "$ecarts" "" "$seuil_warning" "$seuil_critical"
conclure "${presents} fichier(s) ($(octets "$octets_source")), tous présents à destination"
