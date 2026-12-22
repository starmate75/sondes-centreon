#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_noyaux_installes.sh
# Description : Compte les noyaux installés et mesure la place qui reste dans
#               /boot pour le prochain, avant qu'une mise à jour n'échoue
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_noyaux_installes.sh [-w <n>] [-n <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# /boot plein : le nouvel initramfs est écrit à moitié, et la machine ne
# redémarrera pas. Le seuil en pourcentage ne dit rien, puisqu'un noyau pèse de
# 80 à 250 Mo selon les pilotes ; la sonde mesure celui qui tourne.
#
# Contrôles :
#   - place insuffisante pour -n noyau(x) de plus (défaut 1) → CRITICAL
#   - noyaux installés ≥ -w (défaut 5) → WARNING
#   - initramfs du noyau courant absent ou vide → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Exiger de la place pour deux noyaux :
#   ./check_noyaux_installes.sh -n 2 -w 4
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_noyaux_installes]=/usr/lib/nagios/plugins/check_noyaux_installes.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=5
places=1

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Noyaux installés avant WARNING (défaut 5)
  -n  Nombre de noyaux qui doivent encore tenir dans /boot (défaut 1)
AIDE
}

while getopts "w:n:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        n) places="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning places; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Noyaux installés"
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

courant=$(uname -r); nombre=0
for f in /boot/vmlinuz-* /boot/vmlinux-*; do [[ -f "$f" && "$f" != *rescue* ]] && nombre=$((nombre + 1)); done
(( nombre > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun noyau dans /boot (conteneur, ou démarrage particulier)"; exit $UNKNOWN; }
poids=0; amorce=0
for f in /boot/*"${courant}"*; do
    [[ -f "$f" ]] || continue
    t=$(stat -c %s "$f" 2>/dev/null); poids=$((poids + ${t:-0}))
    [[ "$f" =~ (initrd|initramfs) && "$f" != *kdump* ]] && amorce=${t:-0}
done
libre=$(df -Pk /boot | awk 'NR == 2 { print $4 * 1024 }')
(( poids == 0 )) && signaler $WARNING "le noyau courant ${courant} n'est plus dans /boot"
(( poids > 0 && amorce < 1048576 )) && signaler $CRITICAL "initramfs du noyau courant absent ou vide"
possibles=$(( poids > 0 ? libre / poids : 0 ))
(( poids > 0 )) && LC_ALL=C awk -v p="$possibles" -v n="$places" 'BEGIN { exit !(p < n) }' && signaler $CRITICAL "$(octets "$libre") libres dans /boot pour un noyau de $(octets "$poids") : la prochaine mise à jour échouera"
comparer "$nombre" "$seuil_warning" "" "${nombre} noyaux installés (apt autoremove ou dnf remove --oldinstallonly)"
mesure noyaux "$nombre" "" "$seuil_warning"
mesure place_libre "$((libre / 1048576))" "Mo"
mesure taille_noyau "$((poids / 1048576))" "Mo"
conclure "${nombre} noyau(x), $(octets "$libre") libres dans /boot, de quoi en recevoir ${possibles} de plus"
