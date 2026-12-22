#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_urbackup.sh
# Description : Contrôle un serveur UrBackup : clients sans sauvegarde de
#               fichiers ou d'image récente, et clients qu'on ne voit plus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_urbackup.sh [-b <valeur>] [-w <n>] [-c <n>] [-i <n>]
#               [-A <n>] [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un poste rebaptisé devient un nouveau client, et l'ancien reste dans la liste
# avec sa dernière sauvegarde. La sonde écarte ceux qui n'ont plus été vus
# depuis -A jours, en donnant leur nombre, et juge les autres.
#
# Droits : root, donc sudo dans la commande NRPE ; ou le compte urbackup
#
# Contrôles :
#   - dernière sauvegarde de fichiers plus vieille que -w / -c heures (défaut
#     30 / 72)
#   - client vu récemment et jamais sauvegardé → CRITICAL
#   - avec -i, dernière image plus vieille que -i jours → WARNING
#   - serveur arrêté → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Portables, absents le week-end :
#   ./check_urbackup.sh -w 80 -c 170 -i 40
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_urbackup]=/usr/bin/sudo /usr/lib/nagios/plugins/check_urbackup.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

base="/var/urbackup/backup_server.db"
seuil_warning=30
seuil_critical=72
image=""
absent=30
exclusion=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -b  Base du serveur (défaut /var/urbackup/backup_server.db)
  -w  Âge de la dernière sauvegarde de fichiers avant WARNING, en heures
      (défaut 30)
  -c  Âge de la dernière sauvegarde de fichiers avant CRITICAL, en heures
      (défaut 72)
  -i  Âge de la dernière image avant WARNING, en jours (facultatif)
  -A  Ignorer les clients invisibles depuis plus de tant de jours (défaut 30)
  -E  Expression régulière des clients à ignorer
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "b:w:c:i:A:E:t:h" opt; do
    case $opt in
        b) base="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        i) image="$OPTARG" ;;
        A) absent="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical image absent delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in sqlite3 timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="UrBackup"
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
[[ -r "$base" ]] || { echo "UNKNOWN - ${prefixe} : ${base} introuvable ou illisible par $(id -un)"; exit $UNKNOWN; }
pgrep -x urbackupsrv >/dev/null || signaler $CRITICAL "serveur urbackupsrv arrêté"
executer clients sqlite3 -readonly -separator "$SEP" "file:${base}?mode=ro" "SELECT name, coalesce(strftime('%s', lastbackup), 0), coalesce(strftime('%s', lastbackup_image), 0), coalesce(strftime('%s', lastseen), 0) FROM clients WHERE coalesce(delete_pending, 0) = 0 ORDER BY name"
total=0; oublies=0; doyen=0; maintenant=$(date +%s)
while IFS="$SEP" read -r nom fichiers images vu; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    (( (maintenant - vu) / 86400 > ${absent%.*} )) && { oublies=$((oublies + 1)); continue; }
    total=$((total + 1))
    if (( fichiers == 0 )); then signaler $CRITICAL "${nom} : jamais sauvegardé"
    else
        age_h=$(( (maintenant - fichiers) / 3600 )); (( age_h > doyen )) && doyen=$age_h
        comparer "$age_h" "$seuil_warning" "$seuil_critical" "${nom} : dernière sauvegarde il y a $(duree $((age_h * 3600)))"
    fi
    [[ -z "$image" ]] && continue
    if (( images == 0 )); then signaler $WARNING "${nom} : aucune image"; else age_j=$(( (maintenant - images) / 86400 )); comparer "$age_j" "$image" "" "${nom} : dernière image il y a ${age_j} j"; fi
done <<< "$clients"
mesure clients "$total"
mesure clients_disparus "$oublies"
mesure age_maximal "$doyen" "h" "$seuil_warning" "$seuil_critical"
if (( total == 0 && ${#problemes[@]} == 0 )); then echo "UNKNOWN - ${prefixe} : aucun client suivi"; exit $UNKNOWN; fi
conclure "${total} client(s) sauvegardés, le plus ancien il y a ${doyen} h, ${oublies} disparu(s) depuis plus de ${absent} j"
