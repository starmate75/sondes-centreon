#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_paquets_modifies.sh
# Description : Compare les programmes et bibliothèques installés aux sommes de
#               contrôle de leur paquet, pour repérer un fichier remplacé ou
#               corrompu
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_paquets_modifies.sh [-E <valeur>] [-P <valeur>] [-T]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un binaire de sshd ou de login qui ne correspond plus à son paquet :
# compromission, disque défaillant, ou copie faite à la main par un collègue.
# Les fichiers de configuration, modifiés par nature, ne sont pas examinés.
#
# Un attaquant méticuleux peut aussi réécrire la base des paquets : la sonde
# complète un contrôle d'intégrité externe, elle ne le remplace pas.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - programme ou bibliothèque différent de son paquet → CRITICAL
#   - fichier livré par le paquet et disparu → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Deux paquets précis :
#   ./check_paquets_modifies.sh -P openssh-server,sudo
#
#   Tout le système, une fois par semaine :
#   ./check_paquets_modifies.sh -T -t 900
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_paquets_modifies]=/usr/bin/sudo /usr/lib/nagios/plugins/check_paquets_modifies.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

exclusion=""
paquets=""
tous=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -E  Expression régulière des fichiers à ignorer
  -P  Ne vérifier que ces paquets, séparés par des virgules (défaut : ceux qui
      comptent pour l'accès à la machine)
  -T  Vérifier tous les paquets (plusieurs minutes : -t 600)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "E:P:Tt:h" opt; do
    case $opt in
        E) exclusion="$OPTARG" ;;
        P) paquets="$OPTARG" ;;
        T) tous=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
command -v timeout >/dev/null 2>&1 || { echo "UNKNOWN - timeout introuvable"; exit $UNKNOWN; }

prefixe="Intégrité des paquets"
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
defaut_deb="openssh-server openssh-client sudo login passwd coreutils bash libpam-modules libpam0g systemd util-linux procps iproute2 libc6 mount cron"
defaut_rpm="openssh-server openssh-clients sudo util-linux shadow-utils coreutils bash pam systemd procps-ng iproute glibc cronie"
if command -v debsums >/dev/null 2>&1; then
    codes_admis="0|1|2|3"
    if (( tous == 1 )); then executer rapport debsums
    else
        liste=()
        for p in $( [[ -n "$paquets" ]] && tr ',' ' ' <<< "$paquets" || echo "$defaut_deb"); do dpkg-query -W -f '${db:Status-Abbrev}' "$p" 2>/dev/null | grep -q '^.i' && liste+=("$p"); done
        (( ${#liste[@]} > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun des paquets demandés n'est installé"; exit $UNKNOWN; }
        executer rapport debsums "${liste[@]}"
    fi
    examines=$(grep -cE ' (OK|FAILED|REPLACED)$' <<< "$rapport")
    alteres=$(awk '$NF == "FAILED" { print $1 }' <<< "$rapport")
    absents=$(sed -nE 's/^debsums: missing file ([^ ]+).*/\1/p' "$journal_erreurs")
elif command -v rpm >/dev/null 2>&1; then
    codes_admis="0|[1-9][0-9]*"
    if (( tous == 1 )); then executer rapport rpm -Va --noconfig --nodeps --nomtime --nouser --nogroup --nomode --nocaps
    else
        liste=()
        for p in $( [[ -n "$paquets" ]] && tr ',' ' ' <<< "$paquets" || echo "$defaut_rpm"); do rpm -q "$p" >/dev/null 2>&1 && liste+=("$p"); done
        (( ${#liste[@]} > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun des paquets demandés n'est installé"; exit $UNKNOWN; }
        executer rapport rpm -V --noconfig --nodeps --nomtime --nouser --nogroup --nomode --nocaps "${liste[@]}"
    fi
    examines=$( { (( tous == 1 )) && rpm -qal || rpm -ql "${liste[@]}"; } 2>/dev/null | wc -l)
    # Troisième caractère : 5 = somme différente ; la lettre isolée (c, d, g) marque configuration et documentation
    alteres=$(awk '/^..5/ && $2 !~ /^[cdgl]$/ { print $NF }' <<< "$rapport")
    absents=$(awk '$1 == "missing" && $2 !~ /^[cdgl]$/ { print $2 }' <<< "$rapport")
else
    echo "UNKNOWN - ${prefixe} : debsums absent (apt install debsums)"; exit $UNKNOWN
fi
(( examines > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun fichier vérifié"; exit $UNKNOWN; }
[[ -n "$exclusion" ]] && { alteres=$(grep -vE -- "$exclusion" <<< "$alteres"); absents=$(grep -vE -- "$exclusion" <<< "$absents"); }
na=$(grep -c . <<< "$alteres"); nb=$(grep -c . <<< "$absents")
(( na > 0 )) && signaler $CRITICAL "${na} fichier(s) différent(s) de leur paquet : $(head -5 <<< "$alteres" | paste -sd, | sed 's/,/, /g')"
(( nb > 0 )) && signaler $WARNING "${nb} fichier(s) disparu(s) : $(head -5 <<< "$absents" | paste -sd, | sed 's/,/, /g')"
mesure fichiers_verifies "$examines"
mesure fichiers_alteres "$na" "" "" 1
mesure fichiers_disparus "$nb" "" 1
conclure "${examines} fichiers vérifiés, tous conformes à leur paquet"
