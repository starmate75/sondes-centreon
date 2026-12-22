#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_lvm_thin.sh
# Description : Surveille les pools LVM à allocation progressive (thin) :
#               données, métadonnées et promesses faites au-delà du disque réel
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_lvm_thin.sh [-w <n>] [-c <n>] [-S <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un pool plein fige ou corrompt d'un coup tous les volumes qu'il porte, alors
# que chacun se croit à moitié vide. Les métadonnées, quelques dizaines de
# mégaoctets, se remplissent à part et sont bien plus longues à réparer. C'est
# le stockage par défaut de Proxmox VE.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - données ou métadonnées ≥ -w / -c % (défaut 80 / 90)
#   - pool en erreur, en lecture seule ou à vérifier → CRITICAL
#   - extension automatique désactivée alors que le groupe a de la place →
#     signalé dans la sortie
#   - somme des volumes ≥ -S % du pool (facultatif) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Surallocation limitée à deux fois :
#   ./check_lvm_thin.sh -S 200
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_lvm_thin]=/usr/bin/sudo /usr/lib/nagios/plugins/check_lvm_thin.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

seuil_warning=80
seuil_critical=90
surallocation=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Remplissage avant WARNING, en % (défaut 80)
  -c  Remplissage avant CRITICAL, en % (défaut 90)
  -S  Volume promis avant WARNING, en % de la taille réelle (facultatif)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "w:c:S:t:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        S) surallocation="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical surallocation delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in lvs vgs jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="LVM thin"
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
executer rapport lvs --reportformat json --units b --nosuffix -o vg_name,lv_name,lv_size,data_percent,metadata_percent,lv_attr,pool_lv,lv_health_status,seg_monitor
total=0; maximum_d=0; maximum_m=0; promesse_max=0; dormants=""
seuil_auto=$(timeout "$delai" lvmconfig --type full activation/thin_pool_autoextend_threshold 2>/dev/null | cut -d= -f2)
while IFS="$SEP" read -r nom taille donnees meta attributs sante promis suivi; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1)); d=${donnees%.*}; m=${meta%.*}
    (( ${d:-0} > maximum_d )) && maximum_d=$d
    (( ${m:-0} > maximum_m )) && maximum_m=$m
    [[ -n "$sante" ]] && signaler $CRITICAL "pool ${nom} : ${sante}"
    [[ "${attributs:4:1}" == "a" ]] || signaler $CRITICAL "pool ${nom} inactif"
    comparer "${donnees:-0}" "$seuil_warning" "$seuil_critical" "pool ${nom} : données à ${donnees} %"
    comparer "${meta:-0}" "$seuil_warning" "$seuil_critical" "pool ${nom} : métadonnées à ${meta} %"
    p=$(LC_ALL=C awk -v a="$promis" -v t="$taille" 'BEGIN { printf "%d", (t > 0 ? a * 100 / t : 0) }'); (( p > promesse_max )) && promesse_max=$p
    comparer "$p" "$surallocation" "" "pool ${nom} : ${p} % de sa taille promis aux volumes"
    [[ "${seuil_auto:-100}" == "100" || "$suivi" != "monitored" ]] && dormants+="${dormants:+, }${nom}"
done < <(jq -r '[.report[].lv[]] as $v | $v[] | select(.lv_attr | startswith("t")) | . as $p | [.vg_name + "/" + .lv_name, .lv_size, .data_percent, .metadata_percent, .lv_attr, .lv_health_status, ([$v[] | select(.pool_lv == $p.lv_name and .vg_name == $p.vg_name) | .lv_size | tonumber] | add // 0), .seg_monitor] | map(tostring) | join("\u001f")' <<< "$rapport")
wait $! || lecture_ratee
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun pool à allocation progressive"; exit $UNKNOWN; }
mesure pools "$total"
mesure donnees_maximum "$maximum_d" "%" "$seuil_warning" "$seuil_critical"
mesure metadonnees_maximum "$maximum_m" "%" "$seuil_warning" "$seuil_critical"
mesure promesse_maximale "$promesse_max" "%" "$surallocation"
conclure "${total} pool(s), données à ${maximum_d} % et métadonnées à ${maximum_m} % au plus, ${promesse_max} % promis${dormants:+, sans extension automatique : ${dormants}}"
