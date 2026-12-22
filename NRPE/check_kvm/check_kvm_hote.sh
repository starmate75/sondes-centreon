#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kvm_hote.sh
# Description : Vérifie qu'un hôte peut faire tourner des machines KVM :
#               virtualisation matérielle, module et périphérique /dev/kvm,
#               virtualisation imbriquée, vhost-net, source d'horloge et
#               vulnérabilités du processeur exploitables depuis un invité
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_kvm_hote.sh [-n on|off] [-v] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur.
#
# Une mise à jour du BIOS remet souvent VT-x / AMD-V à « désactivé » : l'hôte
# redémarre normalement, libvirt aussi, et ce sont les domaines qui refusent
# de démarrer (« KVM is not available »). Cette sonde le voit avant eux.
#
# Contrôles :
#   - drapeau vmx / svm absent des processeurs    → CRITICAL (désactivé dans le
#     micrologiciel, ou hôte lui-même virtualisé sans imbrication)
#   - module kvm_intel / kvm_amd non chargé        → CRITICAL
#   - /dev/kvm absent ou pas en caractère          → CRITICAL
#   - virtualisation imbriquée différente de -n    → WARNING (défaut : relevée
#     sans attente)
#   - /dev/vhost-net absent                        → WARNING : le réseau virtio
#     des invités passe alors par l'espace utilisateur de QEMU, plusieurs fois
#     plus lent
#   - source d'horloge autre que tsc               → WARNING : le noyau a jugé
#     le TSC instable, kvm-clock des invités dérive et l'hôte ralentit (hpet)
#   - vulnérabilité processeur sans protection, ou protégée seulement
#     hyperthreading coupé (« SMT vulnerable »)    → WARNING (-v : ignorer) ;
#     sur un hyperviseur, un invité peut lire la mémoire des autres
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Hôte d'un labo qui virtualise des hyperviseurs (imbrication exigée) :
#   ./check_kvm_hote.sh -n on
#
#   --- Intégration NRPE ---
#   command[check_kvm_hote]=/usr/lib/nagios/plugins/check_kvm_hote.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_kvm_hote
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

imbrication_attendue=""
ignorer_vulnerabilites=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -n  Virtualisation imbriquée attendue : on ou off (défaut : pas de contrôle)
  -v  Ne pas alerter sur les vulnérabilités du processeur
AIDE
}

while getopts "n:vh" opt; do
    case $opt in
        n) imbrication_attendue="$OPTARG" ;;
        v) ignorer_vulnerabilites=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
[[ -z "$imbrication_attendue" || "$imbrication_attendue" =~ ^(on|off)$ ]] || { echo "UNKNOWN - -n attend on ou off"; exit $UNKNOWN; }

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

prefixe="Hôte KVM $(uname -n)"

if grep -qw vmx /proc/cpuinfo; then
    fabricant="Intel VT-x"; module="kvm_intel"
elif grep -qw svm /proc/cpuinfo; then
    fabricant="AMD-V"; module="kvm_amd"
else
    fabricant=""; module=""
    signaler $CRITICAL "virtualisation matérielle invisible (ni vmx ni svm : désactivée dans le BIOS/UEFI, ou hôte virtualisé sans imbrication)"
fi

if [[ -n "$module" ]]; then
    if [[ ! -d "/sys/module/${module}" ]]; then
        motif=""
        message_noyau=$(timeout 15 journalctl -k -b --no-pager -q 2>/dev/null | grep -m1 -iE 'kvm.*(disabled by bios|not enabled|support.*disabled)' || true)
        [[ -n "$message_noyau" ]] && motif=" : ${message_noyau##*kernel: }"
        signaler $CRITICAL "module ${module} non chargé${motif}"
    fi
fi

if [[ ! -c /dev/kvm ]]; then
    signaler $CRITICAL "/dev/kvm absent : aucun domaine KVM ne peut démarrer"
fi

imbrication="?"
if [[ -n "$module" && -r "/sys/module/${module}/parameters/nested" ]]; then
    case $(cat "/sys/module/${module}/parameters/nested") in
        Y|1) imbrication="on" ;;
        *) imbrication="off" ;;
    esac
    [[ -n "$imbrication_attendue" && "$imbrication" != "$imbrication_attendue" ]] && signaler $WARNING "virtualisation imbriquée ${imbrication}, attendue ${imbrication_attendue} (options ${module} nested=)"
fi

[[ -c /dev/vhost-net ]] || signaler $WARNING "/dev/vhost-net absent (module vhost_net) : réseau virtio des invités traité par QEMU en espace utilisateur"

horloge=$(cat /sys/devices/system/clocksource/clocksource0/current_clocksource 2>/dev/null)
if [[ -n "$horloge" && "$horloge" != "tsc" && "$(uname -m)" == "x86_64" ]]; then
    signaler $WARNING "source d'horloge ${horloge} au lieu de tsc (TSC jugé instable : dérive de kvm-clock dans les invités)"
fi

vulnerables=()
smt_exposees=()
if (( ignorer_vulnerabilites == 0 )); then
    for f in /sys/devices/system/cpu/vulnerabilities/*; do
        [[ -r "$f" ]] || continue
        valeur=$(cat "$f")
        if [[ "$valeur" =~ (^|[[:space:]:])Vulnerable ]]; then
            vulnerables+=("$(basename "$f")")
        elif [[ "$valeur" == *"SMT vulnerable"* ]]; then
            smt_exposees+=("$(basename "$f")")
        fi
    done
    (( ${#vulnerables[@]} > 0 )) && signaler $WARNING "processeur sans protection : $(IFS=,; echo "${vulnerables[*]}" | sed 's/,/, /g') (microcode ou noyau)"
    (( ${#smt_exposees[@]} > 0 )) && signaler $WARNING "protection incomplète tant que l'hyperthreading est actif : $(IFS=,; echo "${smt_exposees[*]}" | sed 's/,/, /g') (deux invités sur les fils d'un même cœur)"
fi

perfdata="'vulnerabilites'=$(( ${#vulnerables[@]} + ${#smt_exposees[@]} ));0;;0"
texte_ok="${fabricant}, ${module} chargé, /dev/kvm présent, imbrication ${imbrication}, vhost-net présent, horloge ${horloge:-?}"

if (( etat != OK )); then
    etiquette="WARNING"
    (( etat == CRITICAL )) && etiquette="CRITICAL"
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "${etiquette} - ${prefixe} : ${detail% / } | ${perfdata}"
    exit $etat
fi
echo "OK - ${prefixe} : ${texte_ok} | ${perfdata}"
exit $OK
