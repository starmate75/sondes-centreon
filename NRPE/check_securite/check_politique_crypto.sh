#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_politique_crypto.sh
# Description : Vérifie la politique cryptographique d'un système RHEL, Alma,
#               Rocky ou Fedora : niveau attendu, réellement appliqué, et mode
#               FIPS
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_politique_crypto.sh [-p <valeur>] [-F] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Pour faire marcher une vieille application, quelqu'un passe un jour la
# politique à LEGACY, et TLS 1.0 redevient acceptable pour tous les logiciels
# de la machine. Ce réglage unique commande OpenSSL, GnuTLS, NSS, OpenSSH et
# Kerberos.
#
# Contrôles :
#   - politique LEGACY, ou contenant SHA1 ou AD-SUPPORT-LEGACY → WARNING
#   - différente de celle exigée par -p → CRITICAL
#   - choisie mais pas appliquée, ou fichiers générés retouchés → WARNING
#   - avec -F, mode FIPS inactif → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Politique imposée :
#   ./check_politique_crypto.sh -p DEFAULT:NO-SHA1
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_politique_crypto]=/usr/lib/nagios/plugins/check_politique_crypto.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

politique=""
fips=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Politique exigée, sous-politiques comprises (ex. DEFAULT, FUTURE,
      DEFAULT:NO-SHA1)
  -F  Exiger le mode FIPS du noyau
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "p:Ft:h" opt; do
    case $opt in
        p) politique="$OPTARG" ;;
        F) fips=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in update-crypto-policies timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Politique crypto"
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

executer courante update-crypto-policies --show
[[ -n "$courante" ]] || { echo "UNKNOWN - ${prefixe} : politique illisible"; exit $UNKNOWN; }
if [[ -n "$politique" ]]; then [[ "$courante" == "$politique" ]] || signaler $CRITICAL "politique ${courante} au lieu de ${politique}"
elif [[ "$courante" =~ (^LEGACY|:SHA1|AD-SUPPORT-LEGACY) ]]; then signaler $WARNING "politique affaiblie : ${courante}"; fi
timeout "$delai" update-crypto-policies --is-applied >/dev/null 2>&1; (( $? == 1 )) && signaler $WARNING "${courante} choisie mais pas appliquée (update-crypto-policies --set)"
timeout "$delai" update-crypto-policies --check >/dev/null 2>&1; (( $? == 1 )) && signaler $WARNING "fichiers générés différents de la politique ${courante}, retouchés à la main"
mode=$(cat /proc/sys/crypto/fips_enabled 2>/dev/null)
(( fips == 1 )) && [[ "$mode" != "1" ]] && signaler $CRITICAL "mode FIPS inactif"
mesure mode_fips "${mode:-0}"
mesure anomalies "${#problemes[@]}" "" 1
conclure "${courante} appliquée$([[ "$mode" == "1" ]] && echo ", mode FIPS actif")"
