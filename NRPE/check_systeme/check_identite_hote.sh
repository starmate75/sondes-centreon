#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_identite_hote.sh
# Description : Contrôle l'identité d'une machine Linux : nom, résolution de
#               son propre nom, identifiant machine et clés SSH, pour repérer
#               un clone mal nettoyé
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_identite_hote.sh [-n <valeur>] [-g <valeur>] [-R] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Deux clones qui partagent leur identifiant machine se disputent la même
# adresse DHCP, mélangent leurs journaux centralisés et se confondent dans
# l'inventaire. Un nom qui ne se résout plus ralentit sudo et fait échouer
# Kerberos.
#
# L'identifiant est donné dans la sortie sous forme abrégée : le comparer d'une
# machine à l'autre.
#
# Contrôles :
#   - nom différent de -n → CRITICAL
#   - identifiant machine vide, absent, ou égal à -g → CRITICAL
#   - nom de la machine non résolu → WARNING
#   - clés SSH d'hôte antérieures de plus d'un jour à l'identifiant machine →
#     WARNING : elles viennent du gabarit
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Machine issue d'un modèle :
#   ./check_identite_hote.sh -n srv-web-01 -g 0123456789abcdef0123456789abcdef
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_identite_hote]=/usr/lib/nagios/plugins/check_identite_hote.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

nom_attendu=""
empreinte_gabarit=""
sans_resolution=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -n  Nom attendu (défaut : pas de contrôle)
  -g  Identifiant machine du gabarit, à ne jamais retrouver
  -R  Ne pas vérifier la résolution du nom
AIDE
}

while getopts "n:g:Rh" opt; do
    case $opt in
        n) nom_attendu="$OPTARG" ;;
        g) empreinte_gabarit="$OPTARG" ;;
        R) sans_resolution=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
command -v getent >/dev/null 2>&1 || { echo "UNKNOWN - getent introuvable"; exit $UNKNOWN; }

prefixe="Identité"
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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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

nom=$(uname -n)
[[ -n "$nom_attendu" && "$nom" != "$nom_attendu" ]] && signaler $CRITICAL "la machine s'appelle ${nom} au lieu de ${nom_attendu}"
[[ "$nom" =~ ^(localhost|localhost\.localdomain|\(none\))$ ]] && signaler $CRITICAL "aucun nom défini (${nom})"
identifiant=$(cat /etc/machine-id 2>/dev/null)
if [[ ! "$identifiant" =~ ^[0-9a-f]{32}$ ]]; then signaler $CRITICAL "identifiant machine absent ou vide (/etc/machine-id)"
elif [[ -n "$empreinte_gabarit" && "$identifiant" == "$empreinte_gabarit" ]]; then signaler $CRITICAL "identifiant machine identique à celui du gabarit"; fi
adresse="non vérifiée"
if (( sans_resolution == 0 )); then
    adresse=$(timeout 10 getent hosts "$nom" | awk 'NR == 1 { print $1 }')
    [[ -z "$adresse" ]] && { signaler $WARNING "le nom ${nom} ne se résout pas"; adresse="aucune"; }
fi
ancienne=""
for cle in /etc/ssh/ssh_host_*_key.pub; do
    [[ -f "$cle" ]] || continue
    ecart=$(( $(stat -c %Y /etc/machine-id) - $(stat -c %Y "$cle") ))
    (( ecart > 86400 )) && ancienne="${cle##*/}, plus ancienne de $(duree "$ecart")"
done
[[ -n "$ancienne" ]] && signaler $WARNING "clé SSH d'hôte reprise d'un gabarit (${ancienne} que l'identifiant machine)"
mesure anomalies "${#problemes[@]}" "" 1
conclure "${nom} (adresse ${adresse}), identifiant ${identifiant:0:8}…"
