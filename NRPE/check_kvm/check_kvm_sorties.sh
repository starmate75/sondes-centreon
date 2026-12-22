#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kvm_sorties.sh
# Description : Mesure les sorties de machine virtuelle (VM exits) d'un hôte
#               KVM, cause cachée d'un processeur occupé par des invités qui ne
#               font rien
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_kvm_sorties.sh [-w <n>] [-c <n>] [-d <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# À chaque sortie, l'invité s'arrête et l'hôte travaille pour lui. Un pilote
# émulé au lieu de virtio, une horloge mal réglée dans un Windows, un ballon
# qui respire trop : des centaines de milliers de sorties par seconde, et une
# machine lente à tous les étages.
#
# Les compteurs viennent de /sys/kernel/debug/kvm, sans perf ni eBPF.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - sorties par seconde, rapportées aux processeurs virtuels de chaque
#     machine ≥ -w / -c (défaut 150000 / aucun)
#   - debugfs non monté → UNKNOWN ; aucune machine en marche : OK
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Mesure plus longue, sur un hôte chargé :
#   ./check_kvm_sorties.sh -d 10 -w 80000
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_kvm_sorties]=/usr/bin/sudo /usr/lib/nagios/plugins/check_kvm_sorties.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=150000
seuil_critical=""
duree_mesure=3

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Sorties par seconde et par processeur virtuel actif avant WARNING (défaut
      150000)
  -c  Sorties par seconde et par processeur virtuel actif avant CRITICAL
      (défaut : aucun)
  -d  Durée de la mesure, en secondes (défaut 3)
AIDE
}

while getopts "w:c:d:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        d) duree_mesure="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical duree_mesure; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Sorties KVM"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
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
racine=/sys/kernel/debug/kvm
[[ -d "$racine" ]] || { [[ -e /dev/kvm ]] || { echo "UNKNOWN - ${prefixe} : /dev/kvm absent, module KVM non chargé"; exit $UNKNOWN; }; echo "UNKNOWN - ${prefixe} : ${racine} absent, debugfs à monter (mount -t debugfs none /sys/kernel/debug) ou interdit par le verrouillage du noyau"; exit $UNKNOWN; }
# Les compteurs de la machine s'additionnent sur ses processeurs dans le répertoire « pid-descripteur »
relever() {
    local rep
    for rep in "$racine"/[0-9]*-[0-9]*; do
        [[ -r "${rep}/exits" ]] && echo "${rep##*/} $(cat "${rep}/exits" 2>/dev/null || echo 0) $(find "$rep" -maxdepth 1 -name 'vcpu*' 2>/dev/null | wc -l)"
    done
}
avant=$(relever); t0=$(date +%s%N); sleep "$duree_mesure"; apres=$(relever); t1=$(date +%s%N)
total=0; pire=0; pire_nom="aucune"; somme=0
while read -r id valeur vcpu; do
    [[ -z "$id" ]] && continue
    ancien=$(awk -v i="$id" '$1 == i { print $2 }' <<< "$avant"); [[ -n "$ancien" ]] || continue
    total=$((total + 1)); (( vcpu > 0 )) || vcpu=1
    debit=$(( (valeur - ancien) * 1000000000 / (t1 - t0) )); par_vcpu=$((debit / vcpu)); somme=$((somme + debit))
    nom=$(tr '\0' '\n' < "/proc/${id%%-*}/cmdline" 2>/dev/null | awk 'p { sub(/^guest=/, ""); sub(/,.*/, ""); print; exit } /^-name$/ { p = 1 }'); nom=${nom:-processus ${id%%-*}}
    (( par_vcpu >= pire )) && { pire=$par_vcpu; pire_nom=$nom; }
    causes=""
    if LC_ALL=C awk -v a="$par_vcpu" -v b="${seuil_warning:-0}" 'BEGIN { exit !(b > 0 && a >= b) }'; then
        causes=$(for c in io_exits mmio_exits halt_exits irq_exits hypercalls request_irq_exits nmi_window_exits; do [[ -r "${racine}/${id}/${c}" ]] && echo "$(cat "${racine}/${id}/${c}") ${c}"; done | sort -rn | awk 'NR <= 2 { printf "%s%s", (NR > 1 ? ", " : ""), $2 }')
    fi
    comparer "$par_vcpu" "$seuil_warning" "$seuil_critical" "${nom} : ${par_vcpu} sorties/s par processeur virtuel${causes:+, surtout ${causes}}"
done <<< "$apres"
mesure machines "$total"
mesure sorties_par_seconde "$somme"
mesure sorties_par_vcpu_maximum "$pire" "" "$seuil_warning" "$seuil_critical"
(( total == 0 )) && conclure "aucune machine en marche"
conclure "${total} machine(s), ${somme} sorties/s en tout, au plus ${pire} par processeur virtuel (${pire_nom})"
