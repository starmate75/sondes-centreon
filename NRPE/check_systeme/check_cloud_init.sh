#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cloud_init.sh
# Description : Vérifie que cloud-init a terminé la préparation d'une machine
#               virtuelle sans erreur
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_cloud_init.sh [-a <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une instance créée par Terraform ou par un modèle répond au ping et accepte
# SSH alors que la moitié de ses paquets n'a pas été installée. cloud-init
# écrit l'erreur dans son journal et personne ne l'ouvre.
#
# Contrôles :
#   - préparation en échec → CRITICAL, avec la première erreur
#   - terminée avec des avertissements (degraded) → WARNING
#   - toujours en cours après -a minutes (défaut 15) → CRITICAL
#   - cloud-init désactivé ou jamais lancé → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Préparation longue :
#   ./check_cloud_init.sh -a 45
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_cloud_init]=/usr/lib/nagios/plugins/check_cloud_init.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

attente=15
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -a  Durée maximum de préparation, en minutes (défaut 15)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "a:t:h" opt; do
    case $opt in
        a) attente="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in attente delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in cloud-init jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Cloud-init"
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

# Code 1 : erreur fatale ; code 2 : terminé avec des avertissements
codes_admis="0|1|2"
executer rapport cloud-init status --format json
jq -e '.status' <<< "$rapport" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : état illisible (cloud-init 23.4 ou plus récent exigé)"; exit $UNKNOWN; }
IFS="$SEP" read -r situation detail source_donnees erreurs avertissements premiere < <(jq -r '
    [.recoverable_errors // {} | to_entries[] | .value[]?] as $a
    | [.status, (.extended_status // .status), (.datasource // "inconnue"), (.errors // [] | length), ($a | length), ((.errors[0]? // $a[0] // "") | tostring | gsub("[\n\t]"; " ") | .[0:160])]
    | map(tostring) | join("\u001f")' <<< "$rapport")
wait $! || lecture_ratee
allume=$(( $(cut -d. -f1 /proc/uptime) / 60 ))
case $situation in
    error) signaler $CRITICAL "préparation en échec : ${premiere:-voir /var/log/cloud-init.log}" ;;
    running) LC_ALL=C awk -v u="$allume" -v a="$attente" 'BEGIN { exit !(u >= a) }' && signaler $CRITICAL "toujours en cours après ${allume} min" ;;
    done) ;;
    *) echo "UNKNOWN - ${prefixe} : ${situation} (jamais lancé sur cette machine)"; exit $UNKNOWN ;;
esac
[[ "$situation" != "error" && ( "$detail" == degraded* || "$avertissements" -gt 0 ) ]] && signaler $WARNING "terminé avec ${avertissements} avertissement(s) : ${premiere}"
mesure erreurs "$erreurs" "" "" 1
mesure avertissements "$avertissements" "" 1
texte="terminé sans erreur"; [[ "$situation" == "running" ]] && texte="en cours depuis ${allume} min"
conclure "${texte} (source ${source_donnees})"
