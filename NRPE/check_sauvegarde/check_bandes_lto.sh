#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bandes_lto.sh
# Description : Interroge un lecteur de bandes LTO : alertes du lecteur
#               (TapeAlert), nettoyage demandé et bandes du chargeur
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_bandes_lto.sh [-f <valeur>] [-x <valeur>] [-v <n>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le lecteur sait avant tout le monde qu'une bande s'use ou que ses têtes sont
# sales : il le dit par des alertes normalisées, TapeAlert, que les logiciels
# de sauvegarde lisent rarement. Un nettoyage ignoré finit par rendre
# illisibles des bandes en bon état.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - alerte grave (support, matériel, erreur d'écriture ou de lecture) →
#     CRITICAL
#   - nettoyage demandé ou bande en fin de vie → WARNING
#   - avec -x, moins de -v emplacements chargés (défaut 0) → WARNING
#   - lecteur muet → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Lecteur et son chargeur de 24 bandes :
#   ./check_bandes_lto.sh -f /dev/sg3 -x /dev/sg4 -v 5
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_bandes_lto]=/usr/bin/sudo /usr/lib/nagios/plugins/check_bandes_lto.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

lecteur="/dev/sg0"
chargeur=""
vierges=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -f  Périphérique du lecteur, de type sg (défaut /dev/sg0 ; voir lsscsi -g)
  -x  Périphérique du chargeur, de type sg (facultatif)
  -v  Emplacements chargés exigés dans le chargeur (défaut 0)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "f:x:v:t:h" opt; do
    case $opt in
        f) lecteur="$OPTARG" ;;
        x) chargeur="$OPTARG" ;;
        v) vierges="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in vierges delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in tapeinfo timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Bandes LTO"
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
[[ -e "$lecteur" ]] || { signaler $CRITICAL "lecteur absent (${lecteur})"; conclure ""; }
executer infos tapeinfo -f "$lecteur"
grep -q '^Product Type: Tape Drive' <<< "$infos" || { echo "UNKNOWN - ${prefixe} : ${lecteur} n'est pas un lecteur de bandes"; exit $UNKNOWN; }
modele=$(sed -nE "s/^Product ID: '([^']*)'.*/\1/p" <<< "$infos" | sed 's/ *$//')
alertes=0
while IFS= read -r l; do
    [[ -z "$l" ]] && continue
    alertes=$((alertes + 1)); numero=$(grep -oE '\[[0-9]+\]' <<< "$l" | tr -d '[]'); texte=$(sed -E 's/^TapeAlert\[[0-9]+\]: *//' <<< "$l")
    # Numéros normalisés : 20 à 22 nettoyage, 7, 8 et 19 usure ou support bientôt en fin de vie
    case $numero in 20|21|22) signaler $WARNING "nettoyage demandé (${texte})" ;; 7|8|19|1|2) signaler $WARNING "$texte" ;; *) signaler $CRITICAL "alerte ${numero} : ${texte}" ;; esac
done < <(grep '^TapeAlert\[' <<< "$infos")
suite=""
if [[ -n "$chargeur" ]]; then
    command -v mtx >/dev/null 2>&1 || { echo "UNKNOWN - mtx introuvable"; exit $UNKNOWN; }
    executer inventaire mtx -f "$chargeur" status
    pleins=$(grep -cE 'Storage Element [0-9]+(:| IMPORT/EXPORT:)Full' <<< "$inventaire"); vides=$(grep -cE 'Storage Element [0-9]+(:| IMPORT/EXPORT:)Empty' <<< "$inventaire")
    (( pleins + vides > 0 )) || { echo "UNKNOWN - ${prefixe} : inventaire du chargeur illisible"; exit $UNKNOWN; }
    LC_ALL=C awk -v a="$pleins" -v b="$vierges" 'BEGIN { exit !(a < b) }' && signaler $WARNING "${pleins} bande(s) dans le chargeur pour ${vierges} exigée(s)"
    mesure bandes "$pleins"; mesure emplacements_vides "$vides"; suite=", ${pleins} bande(s) sur $((pleins + vides)) emplacements"
fi
charge=$(grep -q '^Ready: yes' <<< "$infos" && echo "bande chargée" || echo "sans bande")
mesure alertes "$alertes" "" 1
conclure "${modele:-lecteur} sans alerte, ${charge}${suite}"
