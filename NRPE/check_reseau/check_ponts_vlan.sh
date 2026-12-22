#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ponts_vlan.sh
# Description : Contrôle les ponts et VLAN d'un serveur Linux : interface
#               attendue absente, port bloqué, support coupé et boucle signalée
#               par STP
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_ponts_vlan.sh [-i <valeur>] [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un VLAN reste « up » quand la carte qui le porte est coupée, un pont aussi
# quand plus rien n'y est raccordé. Et un pont avec STP peut bloquer un port,
# c'est son rôle, sans que personne ne sache lequel.
#
# Contrôles :
#   - interface exigée par -i absente ou arrêtée → CRITICAL
#   - VLAN dont l'interface porteuse n'a plus de lien → CRITICAL
#   - pont activé sans aucun port, ou sans aucun port actif → WARNING
#   - port de pont bloqué par STP → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Un hyperviseur et ses trois réseaux :
#   ./check_ponts_vlan.sh -i br0,br0.120,br-san
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_ponts_vlan]=/usr/lib/nagios/plugins/check_ponts_vlan.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

voulues=""
exclusion="^(docker|br-[0-9a-f]{12}|virbr|veth|tap|vnet|fwbr|fwln|fwpr)"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -i  Interfaces exigées, séparées par des virgules (br0,eno1.120)
  -E  Interfaces à ignorer, expression régulière (défaut : celles des
      conteneurs et machines virtuelles)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "i:E:t:h" opt; do
    case $opt in
        i) voulues="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in ip bridge; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Ponts et VLAN"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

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

executer liens ip -o -d link show
total=0
for v in ${voulues//,/ }; do
    ligne=$(grep -E "^[0-9]+: ${v//./\\.}[@:]" <<< "$liens")
    if [[ -z "$ligne" ]]; then signaler $CRITICAL "${v} absente"; elif [[ "$ligne" != *"<"*[,\<]UP[,\>]* ]]; then signaler $CRITICAL "${v} arrêtée"; elif [[ "$ligne" == *NO-CARRIER* ]]; then signaler $CRITICAL "${v} sans lien"; fi
done
while read -r nom porteuse; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); [[ -e "/sys/class/net/${porteuse}" ]] || continue
    [[ "$(cat "/sys/class/net/${porteuse}/carrier" 2>/dev/null)" == "1" ]] || signaler $CRITICAL "${nom} : ${porteuse}, qui la porte, n'a plus de lien"
done < <(awk '/ vlan (protocol|id)/ { split($2, a, "[@:]"); print a[1], a[2] }' <<< "$liens")
ponts=0; ports=0
for rep in /sys/class/net/*/bridge; do
    [[ -d "$rep" ]] || continue
    pont=${rep%/bridge}; pont=${pont##*/}; [[ -n "$exclusion" && "$pont" =~ $exclusion ]] && continue
    ponts=$((ponts + 1)); n=0; actifs=0; bloques=""
    for p in "/sys/class/net/${pont}/brif"/*; do
        [[ -e "$p" ]] || continue
        n=$((n + 1)); etat_port=$(cat "${p}/state"); [[ "$(cat "/sys/class/net/${p##*/}/carrier" 2>/dev/null)" == "1" ]] && actifs=$((actifs + 1))
        [[ "$etat_port" == "4" ]] && bloques+="${bloques:+, }${p##*/}"
    done
    ports=$((ports + n)); active=$(( $(cat "/sys/class/net/${pont}/flags") & 1 ))
    (( active == 1 && n == 0 )) && signaler $WARNING "pont ${pont} sans aucun port"
    (( active == 1 && n > 0 && actifs == 0 )) && signaler $WARNING "pont ${pont} : aucun de ses ${n} port(s) n'a de lien"
    [[ -n "$bloques" ]] && signaler $WARNING "pont ${pont} : STP bloque ${bloques}, boucle dans le réseau"
done
mesure vlan "$total"
mesure ponts "$ponts"
mesure ports_de_pont "$ports"
conclure "${ponts} pont(s) et ${ports} port(s), ${total} VLAN, tous reliés"
