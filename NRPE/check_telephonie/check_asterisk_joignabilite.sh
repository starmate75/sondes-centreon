#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_asterisk_joignabilite.sh
# Description : Surveille les trunks et téléphones PJSIP d'un Asterisk par leur
#               réponse réelle : contacts injoignables et temps de réponse
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_asterisk_joignabilite.sh [-T <valeur>] [-n <n>]
#               [-w <n>] [-c <n>] [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un trunk reconnu par son adresse IP ne s'enregistre jamais : « pjsip show
# registrations » n'en dit rien. Il faut lui régler qualify_frequency pour
# qu'Asterisk l'interroge.
#
# Le compte doit appartenir au groupe asterisk.
#
# Contrôles :
#   - Trunk injoignable, ou nommé par -T et sans aucun contact → CRITICAL
#   - Autre contact injoignable → WARNING
#   - Temps de réponse de chaque contact
#   - Contact jamais interrogé (qualify_frequency à 0) → UNKNOWN pour un trunk
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Deux trunks critiques, les téléphones ignorés :
#   ./check_asterisk_joignabilite.sh -T '^(operateur|secours)/' -E '^[0-9]+/'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_asterisk_joignabilite]=/usr/lib/nagios/plugins/check_asterisk_joignabilite.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

trunks=""
minimum=1
rep_warn=200
rep_crit=""
exclusion=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -T  Expression régulière des trunks : leur perte est CRITICAL (défaut :
      aucun, toute perte est WARNING)
  -n  Contacts joignables exigés, CRITICAL en dessous (défaut 1)
  -w  Temps de réponse en ms, WARNING (défaut 200)
  -c  Temps de réponse en ms, CRITICAL (défaut : aucun)
  -E  Expression régulière des contacts à ignorer
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "T:n:w:c:E:t:h" opt; do
    case $opt in
        T) trunks="$OPTARG" ;;
        n) minimum="$OPTARG" ;;
        w) rep_warn="$OPTARG" ;;
        c) rep_crit="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in minimum rep_warn rep_crit delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v asterisk >/dev/null 2>&1 || { echo "UNKNOWN - asterisk introuvable"; exit $UNKNOWN; }

prefixe="Contacts Asterisk"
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

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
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

codes_admis='[0-9]+'
executer brut asterisk -rx "pjsip show contacts"
[[ "$brut" == *"Unable to connect"* || -z "$brut" ]] && { signaler $CRITICAL "Asterisk arrêté, ou prise /run/asterisk/asterisk.ctl interdite à $(id -un)"; conclure ""; }
[[ "$brut" == *"No such command"* ]] && { signaler $UNKNOWN "PJSIP absent de cet Asterisk"; conclure ""; }
lus=0; joignables=0; trunks_vus=0; pire=0; pire_nom=""
while read -r nom situation reponse; do
    [[ -z "$nom" ]] && continue
    trunk=0
    [[ -n "$trunks" && "$nom" =~ $trunks ]] && { trunk=1; trunks_vus=$((trunks_vus + 1)); }
    (( trunk == 0 )) && [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    lus=$((lus + 1))
    case $situation in
        Avail)
            joignables=$((joignables + 1))
            comparer "$reponse" "$rep_warn" "$rep_crit" "${nom} répond en ${reponse} ms"
            (( trunk == 1 )) && mesure "reponse_${nom%%/*}" "$reponse" ms "$rep_warn" "$rep_crit"
            if (( $(awk -v a="$reponse" -v b="$pire" 'BEGIN { print (a > b) }') )); then pire=$reponse; pire_nom=$nom; fi ;;
        NonQual*|Unknown|Created)
            if (( trunk == 1 )); then signaler $UNKNOWN "trunk ${nom} jamais interrogé (qualify_frequency)"
            else joignables=$((joignables + 1)); fi ;;
        *) if (( trunk == 1 )); then signaler $CRITICAL "trunk ${nom} injoignable"; else signaler $WARNING "${nom} injoignable"; fi ;;
    esac
done < <(awk '$1 == "Contact:" && $2 !~ /^</ { print $2, $(NF - 1), $NF }' <<< "$brut")
[[ -n "$trunks" ]] && (( trunks_vus == 0 )) && signaler $CRITICAL "aucun contact ne correspond aux trunks attendus"
[[ -n "$minimum" ]] && (( joignables < ${minimum%.*} )) && signaler $CRITICAL "${joignables} contact(s) joignable(s), ${minimum} exigé(s)"
mesure contacts "$lus"
mesure contacts_joignables "$joignables"
conclure "${joignables} contact(s) joignable(s) sur ${lus}${pire_nom:+, au plus ${pire} ms (${pire_nom})}"
