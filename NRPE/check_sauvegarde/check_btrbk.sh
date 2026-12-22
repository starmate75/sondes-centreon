#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_btrbk.sh
# Description : Vérifie btrbk : dernier instantané et dernière copie de chaque
#               sous-volume, envois restés en plan
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_btrbk.sh [-f <valeur>] [-w <n>] [-c <n>] [-L] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# btrbk crée d'abord l'instantané, puis l'envoie. Quand le disque distant est
# plein, la première étape continue de réussir, et la liste locale paraît
# parfaite. C'est l'âge de la copie qui compte.
#
# Le nom des instantanés doit porter une date (timestamp_format long ou
# long-iso pour l'heure).
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - copie la plus récente plus vieille que -w / -c heures (défaut 26 / 50)
#   - sous-volume sans aucune copie → CRITICAL (avec -L, sans aucun instantané)
#   - copie inachevée sur la destination → WARNING (btrbk clean)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Destination lente, par SSH :
#   ./check_btrbk.sh -t 55 -w 30
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_btrbk]=/usr/bin/sudo /usr/lib/nagios/plugins/check_btrbk.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

configuration=""
seuil_warning=26
seuil_critical=50
local_seul=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -f  Fichier de configuration (défaut : celui de btrbk)
  -w  Âge de la dernière copie avant WARNING, en heures (défaut 26)
  -c  Âge de la dernière copie avant CRITICAL, en heures (défaut 50)
  -L  Instantanés locaux sans destination : juger leur âge à la place
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "f:w:c:Lt:h" opt; do
    case $opt in
        f) configuration="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        L) local_seul=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in btrbk timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="btrbk"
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
options=(); [[ -n "$configuration" ]] && options+=(-c "$configuration")
executer prevus btrbk "${options[@]}" --format=raw list config
executer liste btrbk "${options[@]}" --format=raw list latest
champ() { sed -nE "s/.*(^| )$2='([^']*)'.*/\2/p" <<< "$1"; }
total=0; doyen=0; vus=$'\n'
# La configuration dit ce qui devrait exister : un sous-volume jamais copié n'apparaît pas dans l'autre liste
while IFS= read -r p; do
    [[ "$p" == format=* ]] || continue
    source=$(champ "$p" source_url); cible=$(champ "$p" target_url); nom=$source
    (( local_seul == 1 )) && { [[ "$vus" == *$'\n'"${source}"$'\n'* ]] && continue; vus+="${source}"$'\n'; } || nom+=" vers ${cible:-aucune destination}"
    total=$((total + 1))
    if (( local_seul == 1 )); then juge=$(while IFS= read -r l; do [[ "$(champ "$l" source_url)" == "$source" ]] && champ "$l" snapshot_subvolume; done <<< "$liste" | sort | tail -n 1)
    else juge=$(while IFS= read -r l; do [[ "$(champ "$l" source_url)" == "$source" && "$(champ "$l" target_url)" == "${cible%/}/"* && "$(champ "$l" status)" != "incomplete" ]] && champ "$l" target_url; done <<< "$liste" | sort | tail -n 1); fi
    [[ -n "$juge" ]] || { signaler $CRITICAL "${nom} : aucun$( (( local_seul == 1 )) && echo " instantané" || echo "e copie")"; continue; }
    quand=$(grep -oE '\.[0-9]{8}(T[0-9]{4,6})?([+-][0-9]{4})?(_[0-9]+)?$' <<< "$juge" | sed 's/^\.//;s/_[0-9]*$//')
    [[ -n "$quand" ]] || { signaler $UNKNOWN "${nom} : date illisible dans ${juge##*/}"; continue; }
    jour=${quand:0:8}; heure=$(sed -nE 's/^[0-9]{8}T([0-9]{2})([0-9]{2}).*/\1:\2/p' <<< "$quand"); fuseau=$(grep -oE '[+-][0-9]{4}$' <<< "$quand")
    age_h=$(( ($(date +%s) - $(date -d "${jour} ${heure:-00:00} ${fuseau}" +%s)) / 3600 )); (( age_h > doyen )) && doyen=$age_h
    comparer "$age_h" "$seuil_warning" "$seuil_critical" "${nom} : dernier$( (( local_seul == 1 )) && echo " instantané" || echo "e copie") il y a $(duree $((age_h * 3600)))"
done <<< "$prevus"
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun sous-volume dans la configuration"; exit $UNKNOWN; }
if (( local_seul == 0 )); then
    codes_admis="0|1|2|10"; executer bilan btrbk "${options[@]}" --format=raw stats
    restes=$(grep -oE "(incomplete|garbled)='?[1-9][0-9]*" <<< "$bilan" | tr -cd '0-9\n' | awk '{ s += $1 } END { print s + 0 }')
    (( restes > 0 )) && signaler $WARNING "${restes} copie(s) inachevée(s) sur la destination (btrbk clean)"
fi
mesure sous_volumes "$total"
mesure age_maximal "$doyen" "h" "$seuil_warning" "$seuil_critical"
conclure "${total} sous-volume(s) à jour, la plus ancienne copie date de ${doyen} h"
