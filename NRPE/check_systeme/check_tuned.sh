#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_tuned.sh
# Description : Vérifie que le profil de performance TuneD attendu est actif et
#               réellement appliqué
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_tuned.sh [-p <valeur>] [-V] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un profil change au gré d'une installation ou d'un essai de performance, et
# un réglage de sysctl posé ailleurs l'annule en silence. La base de données
# garde alors des pages énormes ou un gouverneur de processeur qui la
# ralentissent.
#
# Contrôles :
#   - service arrêté ou aucun profil actif → CRITICAL
#   - profil différent de -p, ou du profil recommandé → WARNING
#   - réglages du profil modifiés depuis (tuned-adm verify) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur de base de données :
#   ./check_tuned.sh -p throughput-performance
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_tuned]=/usr/lib/nagios/plugins/check_tuned.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

attendu=""
sans_controle=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Profil attendu (défaut : le profil recommandé pour la machine)
  -V  Ne pas vérifier l'application des réglages
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "p:Vt:h" opt; do
    case $opt in
        p) attendu="$OPTARG" ;;
        V) sans_controle=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in tuned-adm timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="TuneD"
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

codes_admis="0|1"
executer sortie tuned-adm active
actif=$(sed -n 's/^Current active profile: *//p' <<< "$sortie")
if [[ -z "$actif" ]]; then
    systemctl is-active --quiet tuned || { signaler $CRITICAL "service tuned arrêté"; conclure ""; }
    signaler $CRITICAL "aucun profil actif"; conclure ""
fi
systemctl is-active --quiet tuned || signaler $WARNING "service tuned arrêté, profil ${actif} plus maintenu"
if [[ -z "$attendu" ]]; then executer attendu tuned-adm recommend; origine="recommandé"; else origine="attendu"; fi
[[ "$actif" == "$attendu" ]] || signaler $WARNING "profil ${actif} au lieu de ${attendu} (${origine})"
verifie="non vérifié"
if (( sans_controle == 0 )); then
    executer sortie tuned-adm verify --ignore-missing
    verifie="appliqué"
    (( code_retour == 0 )) || { verifie="modifié"; signaler $WARNING "des réglages du profil ${actif} ont été modifiés depuis (détail dans /var/log/tuned/tuned.log)"; }
fi
mesure anomalies "${#problemes[@]}" "" 1
conclure "profil ${actif} (${origine}), ${verifie}"
