#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nftables.sh
# Description : Vérifie que les règles nftables chargées sont celles du fichier
#               de configuration, avec une politique de rejet
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_nftables.sh [-f <valeur>] [-T <valeur>] [-A] [-F]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un nft flush ruleset passé pendant un dépannage, et la machine n'a plus de
# pare-feu ; le service est toujours « active », puisqu'il n'a fait que charger
# un fichier au démarrage. À l'inverse, une règle ajoutée à la main ne survivra
# pas au redémarrage.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - aucune règle chargée → CRITICAL ; table exigée par -T absente → CRITICAL
#   - aucune chaîne d'entrée ne rejette par défaut → WARNING, sauf avec -A
#   - fichier refusé par nft -c → CRITICAL : le pare-feu sera vide au prochain
#     démarrage
#   - table du fichier absente du noyau → CRITICAL ; nombre de règles différent
#     → WARNING, sauf avec -F
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Deux tables, sur RHEL :
#   ./check_nftables.sh -f /etc/sysconfig/nftables.conf -T inet/filter,ip/nat
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_nftables]=/usr/bin/sudo /usr/lib/nagios/plugins/check_nftables.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

fichier="/etc/nftables.conf"
tables=""
sans_rejet=0
sans_fichier=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -f  Fichier de règles (défaut /etc/nftables.conf ;
      /etc/sysconfig/nftables.conf sur RHEL)
  -T  Tables exigées, séparées par des virgules : famille/nom (inet/filter)
  -A  Accepter une chaîne d'entrée sans politique de rejet
  -F  Ne pas comparer au fichier
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "f:T:AFt:h" opt; do
    case $opt in
        f) fichier="$OPTARG" ;;
        T) tables="$OPTARG" ;;
        A) sans_rejet=1 ;;
        F) sans_fichier=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
command -v nft >/dev/null 2>&1 || { echo "UNKNOWN - nft introuvable"; exit $UNKNOWN; }

prefixe="nftables"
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
executer charge nft -s list ruleset
nb=$(grep -cE '^\s+.*\b(accept|drop|reject|masquerade|dnat|snat|jump|goto|return|redirect|queue|notrack|mark|log)\b' <<< "$(grep -vE 'type (filter|nat|route) hook' <<< "$charge")"); nb_tables=$(grep -c '^table ' <<< "$charge")
(( nb_tables == 0 )) && signaler $CRITICAL "aucune règle chargée, la machine n'est pas protégée"
for t in ${tables//,/ }; do grep -qE "^table ${t%%/*} ${t#*/} \{" <<< "$charge" || signaler $CRITICAL "table ${t} absente"; done
if (( nb_tables > 0 && sans_rejet == 0 )); then
    # Politique de rejet, ou dernière règle qui rejette tout
    protege=$(awk '/^table /{ t = $2 } /chain /{ c = 0 } /hook input/ { c = 1; if (/policy drop/) p = 1 } c && /^\s+(counter )?(drop|reject)( |$)/ { p = 1 } c && /^\s+(counter .*)?(jump|goto) /{ j = 1 } END { print p + 0, j + 0 }' <<< "$charge")
    [[ "$protege" == "0 0" ]] && signaler $WARNING "aucune chaîne d'entrée ne rejette par défaut"
fi
if (( sans_fichier == 0 )); then
    [[ "$fichier" == "/etc/nftables.conf" && ! -e "$fichier" && -e /etc/sysconfig/nftables.conf ]] && fichier=/etc/sysconfig/nftables.conf
    if [[ ! -r "$fichier" ]]; then signaler $WARNING "${fichier} absent : rien ne sera chargé au démarrage"
    elif ! erreur=$(nft -c -f "$fichier" 2>&1); then signaler $CRITICAL "${fichier} refusé : $(grep -m1 Error <<< "$erreur" | cut -c1-120)"
    else
        # Le fichier est rejoué dans un espace réseau vide, puis relu sous la même forme que le noyau
        prevu=$(unshare -n sh -c 'nft -f "$1" 2>/dev/null; nft -s list ruleset' sh "$fichier" 2>/dev/null)
        while read -r _ famille nom _; do
            [[ -z "$nom" ]] && continue
            avant=$(awk -v f="$famille" -v n="$nom" '$1 == "table" { p = ($2 == f && $3 == n) } p' <<< "$prevu" | grep -vcE '^\s*(elements|[0-9a-f.:, ]+\}?)$'); apres=$(awk -v f="$famille" -v n="$nom" '$1 == "table" { p = ($2 == f && $3 == n) } p' <<< "$charge" | grep -vcE '^\s*(elements|[0-9a-f.:, ]+\}?)$')
            if (( apres == 0 )); then signaler $CRITICAL "table ${famille} ${nom} du fichier non chargée"
            elif (( avant != apres )); then signaler $WARNING "table ${famille} ${nom} : le noyau et le fichier diffèrent (${apres} lignes contre ${avant})"; fi
        done < <(grep '^table ' <<< "$prevu")
    fi
fi
mesure tables "$nb_tables"
mesure regles "$nb"
conclure "${nb_tables} table(s) et ${nb} règle(s) chargées$( (( sans_fichier == 0 )) && echo ", conformes à ${fichier}")"
