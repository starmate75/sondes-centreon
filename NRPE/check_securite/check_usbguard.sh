#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_usbguard.sh
# Description : Contrôle USBGuard : démon actif, politique de blocage par
#               défaut et périphériques USB refusés
# Version     : 1.1
# Modif       : 1.1 : tableau des états renommé, il masquait une variable
# Usage       : ./check_usbguard.sh [-w <n>] [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un périphérique bloqué, c'est soit une clé trouvée sur le parking, soit le
# nouveau clavier d'un collègue : dans les deux cas, quelqu'un doit regarder.
# La sonde vérifie aussi que le démon bloque vraiment, car une politique «
# allow » laisse tout passer sans prévenir.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - démon arrêté → CRITICAL
#   - politique par défaut « allow » → CRITICAL
#   - périphériques bloqués ou rejetés ≥ -w / -c (défaut 1 / aucun)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Salle informatique :
#   ./check_usbguard.sh -c 1
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_usbguard]=/usr/bin/sudo /usr/lib/nagios/plugins/check_usbguard.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=1
seuil_critical=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Périphériques bloqués avant WARNING (défaut 1)
  -c  Périphériques bloqués avant CRITICAL (facultatif)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "w:c:t:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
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
for outil in usbguard timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="USBGuard"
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

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets (emoji) sont retirés : la base Centreon
# en utf8mb3 refuserait la sortie entière
conclure() {
    local -a etats=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${etats[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

exiger_root
systemctl is-active --quiet usbguard || { signaler $CRITICAL "démon usbguard arrêté : tout périphérique est accepté"; conclure ""; }
executer liste usbguard list-devices
politique=$(timeout "$delai" usbguard get-parameter ImplicitPolicyTarget 2>/dev/null)
[[ -n "$politique" ]] || { echo "UNKNOWN - ${prefixe} : politique illisible"; exit $UNKNOWN; }
[[ "$politique" == "allow" ]] && signaler $CRITICAL "tout périphérique inconnu est accepté (ImplicitPolicyTarget=allow)"
total=$(grep -c . <<< "$liste"); refuses=$(grep -E '^[0-9]+: (block|reject)' <<< "$liste")
nombre=$(grep -c . <<< "$refuses"); noms=$(sed -nE 's/^[0-9]+: [a-z]+ id ([^ ]+).* name "([^"]*)".*/\2 (\1)/p' <<< "$refuses" | head -n 3 | paste -sd, | sed 's/,/, /g')
comparer "$nombre" "$seuil_warning" "$seuil_critical" "${nombre} périphérique(s) bloqué(s) : ${noms}"
mesure peripheriques "$total"
mesure bloques "$nombre" "" "$seuil_warning" "$seuil_critical"
conclure "${total} périphérique(s) autorisé(s), les inconnus sont bloqués"
