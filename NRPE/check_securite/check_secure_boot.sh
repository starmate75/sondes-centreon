#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_secure_boot.sh
# Description : Vérifie que le démarrage sécurisé UEFI est actif, que le noyau
#               est verrouillé et qu'aucun module non signé n'est chargé
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_secure_boot.sh [-M] [-V] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une mise à jour du BIOS remet parfois le démarrage sécurisé à zéro, et rien
# ne le dit une fois Linux démarré. Le verrouillage du noyau (lockdown) en est
# la suite logique : sans lui, root peut encore lire et modifier le noyau en
# mémoire.
#
# Contrôles :
#   - machine démarrée en BIOS hérité, ou démarrage sécurisé inactif → CRITICAL
#   - mode d'installation (clés effaçables sans mot de passe) → CRITICAL
#   - noyau non verrouillé → WARNING, sauf avec -V
#   - module non signé chargé → WARNING, sauf avec -M
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Poste avec un pilote graphique compilé sur place :
#   ./check_secure_boot.sh -M
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_secure_boot]=/usr/lib/nagios/plugins/check_secure_boot.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

modules_ok=0
verrou_ok=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -M  Accepter les modules non signés (pilotes compilés sur place)
  -V  Accepter un noyau non verrouillé (lockdown)
AIDE
}

while getopts "MVh" opt; do
    case $opt in
        M) modules_ok=1 ;;
        V) verrou_ok=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
command -v od >/dev/null 2>&1 || { echo "UNKNOWN - od introuvable"; exit $UNKNOWN; }

prefixe="Démarrage sécurisé"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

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

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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

racine=/sys/firmware/efi
if [[ ! -d "$racine" ]]; then signaler $CRITICAL "démarrage en BIOS hérité : pas de démarrage sécurisé possible"; conclure ""; fi
# Variable EFI : quatre octets d'attributs, puis la valeur
lire() { od -An -t u1 -j 4 -N 1 "${racine}/efivars/$1-8be4df61-93ca-11d2-aa0d-00e098032b8c" 2>/dev/null | tr -d ' '; }
actif=$(lire SecureBoot); installation=$(lire SetupMode)
if [[ -z "$actif" ]]; then
    [[ -d "${racine}/efivars" && -n "$(ls -A "${racine}/efivars" 2>/dev/null)" ]] || { echo "UNKNOWN - ${prefixe} : variables EFI illisibles (efivarfs non monté)"; exit $UNKNOWN; }
    signaler $CRITICAL "démarrage sécurisé non pris en charge par ce micrologiciel"
elif [[ "$actif" != "1" ]]; then signaler $CRITICAL "démarrage sécurisé inactif"; fi
[[ "$installation" == "1" ]] && signaler $CRITICAL "mode d'installation : les clés peuvent être remplacées sans contrôle"
verrou=$(sed -nE 's/.*\[([a-z]+)\].*/\1/p' "/sys/kernel/security/lockdown" 2>/dev/null)
(( verrou_ok == 0 )) && [[ "$verrou" == "none" ]] && signaler $WARNING "noyau non verrouillé (lockdown=none)"
# E : module non signé ; O seul (hors arbre) ne suffit pas à conclure
non_signes=$(grep -E '\([A-Z]*E[A-Z]*\)$' /proc/modules 2>/dev/null | awk '{ print $1 }' | paste -sd, | sed 's/,/, /g')
nombre=$(tr ',' '\n' <<< "$non_signes" | grep -c .)
(( modules_ok == 0 && nombre > 0 )) && signaler $WARNING "module(s) non signé(s) : ${non_signes}"
mesure demarrage_securise "$([[ "$actif" == "1" ]] && echo 1 || echo 0)" "" "" 1:
mesure modules_non_signes "$nombre"
conclure "actif, noyau verrouillé (${verrou:-inconnu}), ${nombre} module(s) non signé(s)"
