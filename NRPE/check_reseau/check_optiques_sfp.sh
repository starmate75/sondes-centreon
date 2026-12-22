#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_optiques_sfp.sh
# Description : Lit les modules optiques SFP, SFP+ et QSFP d'un serveur :
#               puissance reçue et émise, température et alarmes du module
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_optiques_sfp.sh [-i <valeur>] [-w <n>] [-T <n>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une fibre pliée ou un connecteur sale ne coupe pas la liaison : la puissance
# reçue baisse, les erreurs montent, et un matin le lien tombe. Chaque module
# porte ses propres seuils, gravés par le fabricant ; ethtool sait les lire.
# Les câbles cuivre directs (DAC) n'ont rien à mesurer.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - alarme haute ou basse du module → CRITICAL ; avertissement → WARNING
#   - puissance reçue nulle alors que l'interface est activée → CRITICAL
#   - avec -w, puissance reçue inférieure à -w dBm → WARNING ; température ≥ -T
#     °C (défaut 70) → WARNING
#   - aucun module optique mesurable → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Deux ports 10 Gb/s, sous -9 dBm :
#   ./check_optiques_sfp.sh -i enp3s0f0,enp3s0f1 -w 9
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_optiques_sfp]=/usr/bin/sudo /usr/lib/nagios/plugins/check_optiques_sfp.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

interfaces=""
rx_warning=""
temperature=70
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -i  Interfaces à lire, séparées par des virgules (défaut : toutes celles qui
      ont un module)
  -w  Puissance reçue minimale avant WARNING, en -dBm sans le signe (défaut :
      seuil du module)
  -T  Température avant WARNING, en °C (défaut 70)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "i:w:T:t:h" opt; do
    case $opt in
        i) interfaces="$OPTARG" ;;
        w) rx_warning="$OPTARG" ;;
        T) temperature="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in rx_warning temperature delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v ethtool >/dev/null 2>&1 || { echo "UNKNOWN - ethtool introuvable"; exit $UNKNOWN; }

prefixe="Optiques"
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
total=0; faible=0; faible_nom=""; sans_mesure=""
if [[ -n "$interfaces" ]]; then liste=${interfaces//,/ }; else liste=$(for d in /sys/class/net/*/device; do d=${d%/device}; echo "${d##*/}"; done); fi
codes_admis="[0-9]+"
for i in $liste; do
    [[ -e "/sys/class/net/${i}" ]] || { [[ -n "$interfaces" ]] && signaler $CRITICAL "${i} absente"; continue; }
    executer lu ethtool -m "$i"
    if (( code_retour != 0 )) || [[ -z "$lu" ]]; then [[ -n "$interfaces" ]] && signaler $UNKNOWN "${i} : aucun module lisible ($(tail -n 1 "$journal_erreurs" | cut -c1-80))"; continue; fi
    if ! grep -qE 'Receiver signal|Rcvr signal|optical power' <<< "$lu"; then sans_mesure+="${sans_mesure:+, }${i}"; continue; fi
    total=$((total + 1)); modele="$(sed -nE 's/^\s*Vendor name\s*: *(.*[^ ]) *$/\1/p' <<< "$lu" | head -n 1) $(sed -nE 's/^\s*Vendor PN\s*: *(.*[^ ]) *$/\1/p' <<< "$lu" | head -n 1)"
    alarmes=$(sed -nE 's/^\s*(.*[^ ]) +alarm\s*(\([^)]*\))?\s*: *On.*/\1/p' <<< "$lu" | paste -sd';' | sed 's/;/, /g'); avertis=$(sed -nE 's/^\s*(.*[^ ]) +warning\s*(\([^)]*\))?\s*: *On.*/\1/p' <<< "$lu" | paste -sd';' | sed 's/;/, /g')
    # Une ligne par voie sur les modules QSFP : la plus faible compte
    recu=$(grep -E 'Receiver signal average optical power|Rcvr signal avg optical power' <<< "$lu" | grep -oE -- '-?([0-9.]+|inf) dBm' | sed 's/ dBm//;s/-inf/-99/' | sort -g | head -n 1)
    chaleur=$(sed -nE 's/^\s*Module temperature\s*: *([0-9.]+) degrees C.*/\1/p' <<< "$lu" | head -n 1)
    active=$(( $(cat "/sys/class/net/${i}/flags") & 1 ))
    if (( active == 1 )) && [[ -n "$recu" ]] && LC_ALL=C awk -v r="$recu" 'BEGIN { exit !(r <= -35) }'; then signaler $CRITICAL "${i} : aucune lumière reçue"
    elif (( active == 1 )); then
        [[ -n "$alarmes" ]] && signaler $CRITICAL "${i} (${modele}) : ${alarmes}, ${recu} dBm reçus"
        [[ -z "$alarmes" && -n "$avertis" ]] && signaler $WARNING "${i} (${modele}) : ${avertis}, ${recu} dBm reçus"
        [[ -n "$rx_warning" && -n "$recu" ]] && LC_ALL=C awk -v r="$recu" -v w="$rx_warning" 'BEGIN { exit !(r < -w) }' && signaler $WARNING "${i} : ${recu} dBm reçus (seuil -${rx_warning})"
    fi
    [[ -n "$chaleur" ]] && comparer "$chaleur" "$temperature" "" "${i} : module à ${chaleur} °C"
    [[ -n "$recu" ]] && { mesure "reception_${i}" "$recu" "dBm"; LC_ALL=C awk -v a="$recu" -v b="$faible" 'BEGIN { exit !(a < b) }' && { faible=$recu; faible_nom=$i; }; }
    [[ -n "$chaleur" ]] && mesure "temperature_${i}" "$chaleur" "C" "$temperature"
done
(( total > 0 || ${#problemes[@]} > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun module optique mesurable${sans_mesure:+ (câbles directs : ${sans_mesure})}"; exit $UNKNOWN; }
conclure "${total} module(s), réception la plus faible ${faible} dBm${faible_nom:+ (${faible_nom})}${sans_mesure:+, câbles directs : ${sans_mesure}}"
