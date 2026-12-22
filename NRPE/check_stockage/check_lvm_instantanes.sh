#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_lvm_instantanes.sh
# Description : Surveille les instantanés LVM classiques, qui deviennent
#               inutilisables dès qu'ils sont pleins, et ceux qu'on a oubliés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_lvm_instantanes.sh [-w <n>] [-c <n>] [-H <n>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un instantané LVM ne prévient pas : plein à 100 %, il est invalidé, et la
# sauvegarde qui le lisait devient fausse. Oublié, il ralentit toutes les
# écritures du volume d'origine, qui doivent être faites deux fois.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - instantané rempli à ≥ -w / -c % (défaut 70 / 90) ; déjà invalide →
#     CRITICAL
#   - instantané plus vieux que -H heures (défaut 72) → WARNING
#   - instantanés d'un pool allégé (thin) : seul leur âge est jugé
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Instantanés gardés une semaine :
#   ./check_lvm_instantanes.sh -H 200 -w 60
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_lvm_instantanes]=/usr/bin/sudo /usr/lib/nagios/plugins/check_lvm_instantanes.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

seuil_warning=70
seuil_critical=90
age=72
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Remplissage avant WARNING, en % (défaut 70)
  -c  Remplissage avant CRITICAL, en % (défaut 90)
  -H  Âge avant WARNING, en heures (défaut 72)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "w:c:H:t:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        H) age="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical age delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in lvs jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Instantanés LVM"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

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
executer rapport lvs --reportformat json --units b --nosuffix -o vg_name,lv_name,origin,snap_percent,lv_time,lv_attr,pool_lv -O -lv_time --config 'report/time_format="%s"'
total=0; maximum=0; doyen=0
while IFS="$SEP" read -r nom origine plein cree attributs pool; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1)); age_h=$(( ($(date +%s) - ${cree%% *}) / 3600 )); (( age_h > doyen )) && doyen=$age_h
    comparer "$age_h" "$age" "" "${nom} (de ${origine}) pris il y a $(duree $((age_h * 3600)))"
    [[ -n "$pool" ]] && continue
    if [[ "${attributs:4:1}" == [IS] || "${attributs:0:1}" == "S" ]]; then signaler $CRITICAL "${nom} : instantané invalide, à supprimer"; continue; fi
    entier=${plein%.*}; (( ${entier:-0} > maximum )) && maximum=$entier
    comparer "${plein:-0}" "$seuil_warning" "$seuil_critical" "${nom} rempli à ${plein} %"
done < <(jq -r '.report[].lv[] | select(.origin != "") | [.vg_name + "/" + .lv_name, .origin, .snap_percent, .lv_time, .lv_attr, .pool_lv] | join("\u001f")' <<< "$rapport")
wait $! || lecture_ratee
mesure instantanes "$total"
mesure remplissage_maximal "$maximum" "%" "$seuil_warning" "$seuil_critical"
mesure age_maximal "$doyen" "h" "$age"
(( total == 0 )) && conclure "aucun instantané"
conclure "${total} instantané(s), rempli(s) à ${maximum} % au plus, le plus ancien de $(duree $((doyen * 3600)))"
