#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_corosync.sh
# Description : Contrôle la communication entre les nœuds d'une grappe Corosync
#               : quorum, votes manquants et liens réseau coupés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_corosync.sh [-v <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Avec deux liens redondants, la coupure du premier ne change rien pour la
# grappe : c'est la suivante qui la partagera en deux. Proxmox VE, Pacemaker et
# les baies logicielles reposent sur Corosync.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - quorum perdu → CRITICAL
#   - votes présents inférieurs aux votes attendus → WARNING
#   - lien coupé vers un nœud présent → WARNING ; tous les liens d'un nœud →
#     CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Grappe de trois nœuds :
#   ./check_corosync.sh -v 3
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_corosync]=/usr/bin/sudo /usr/lib/nagios/plugins/check_corosync.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

votes=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -v  Votes attendus (défaut : ceux de la configuration)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "v:t:h" opt; do
    case $opt in
        v) votes="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in votes delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in corosync-quorumtool corosync-cfgtool timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Corosync"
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
# corosync-quorumtool rend 1 sans quorum et 2 en erreur
codes_admis="0|1"
executer quorum corosync-quorumtool -s
grep -q '^Quorate:' <<< "$quorum" || { signaler $CRITICAL "Corosync ne répond pas ($(tail -1 "$journal_erreurs" | cut -c1-120))"; conclure ""; }
champ() { awk -F': *' -v c="$1" '$1 == c { print $2 + 0; exit }' <<< "$quorum"; }
attendus=${votes:-$(champ 'Expected votes')}; presents=$(champ 'Total votes'); necessaires=$(champ 'Quorum')
grep -qE '^Quorate: +Yes' <<< "$quorum" || signaler $CRITICAL "quorum perdu : ${presents} vote(s) sur ${attendus}, ${necessaires} nécessaires"
(( presents < attendus )) && signaler $WARNING "${presents} vote(s) sur ${attendus} attendus"
executer liens corosync-cfgtool -s
total=0; coupes=0
while IFS="$SEP" read -r noeud nb hors; do
    [[ -z "$noeud" ]] && continue
    total=$((total + nb)); coupes=$((coupes + hors))
    (( hors == 0 )) && continue
    if (( hors == nb )); then signaler $CRITICAL "nœud ${noeud} : aucun lien joignable"; else signaler $WARNING "nœud ${noeud} : ${hors} lien(s) coupé(s) sur ${nb}"; fi
done < <(awk -v sep="$SEP" '/nodeid: *[0-9]+:/ { match($0, /nodeid: *[0-9]+/); id = substr($0, RSTART, RLENGTH); sub(/nodeid: */, "", id); if ($0 ~ /localhost/) next; n[id]++; if ($0 !~ /[^s]connected/ || $0 ~ /disconnected/) h[id]++ } END { for (i in n) print i sep n[i] sep h[i] + 0 }' <<< "$liens")
mesure votes "$presents" "" "" ""
mesure votes_attendus "$attendus"
mesure liens "$total"
mesure liens_coupes "$coupes" "" 1
conclure "quorum atteint, ${presents} vote(s) sur ${attendus}, ${total} lien(s) vers les autres nœuds tous joignables"
