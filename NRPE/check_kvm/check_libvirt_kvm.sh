#!/usr/bin/env bash
# =============================================================================
# NOM         : check_libvirt_kvm.sh
# DESCRIPTION : Vérifie l'état des machines virtuelles KVM via libvirt/virsh
# USAGE       : check_libvirt_kvm.sh [-n <vm_name>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de toutes les VMs KVM :
#   ./check_libvirt_kvm.sh
#
#   Vérification d'une VM spécifique :
#   ./check_libvirt_kvm.sh -n ma_vm_linux
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_libvirt_kvm.sh -n $_SERVICEVMNAME$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_libvirt_kvm]=/usr/lib/nagios/plugins/check_libvirt_kvm.sh -n $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_kvm -a $_SERVICEVMNAME$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_libvirt_kvm : /usr/lib/nagios/plugins/check_libvirt_kvm.sh -n $ARG1$
#   Commande Centreon :
#   check_libvirt_kvm!$_SERVICEVMNAME$$
#
# =============================================================================
# =============================================================================

# Codes de retour Nagios
OK=0
WARNING=1
CRITICAL=2
UNKNOWN=3

# Valeurs par défaut
TIMEOUT=15
NOM_VM=""

# Affichage de l'aide
usage() {
    echo "Usage: $(basename "$0") [-n <vm_name>] [-t <timeout>]"
    echo "  -n  Nom de la VM spécifique à surveiller (défaut: toutes)"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    exit "${UNKNOWN}"
}

# Lecture des options
while getopts "n:t:h" opt; do
    case "${opt}" in
        n) NOM_VM="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit "${UNKNOWN}" ;;
    esac
done

# Les états (« running », « shut off ») sont traduits dans la langue du système ;
# C.UTF-8 et non C, qui mutilerait les noms accentués
export LC_ALL=C.UTF-8

# Sans URI, virsh lancé par un autre utilisateur que root lirait sa session
# personnelle, vide, et non les VM de l'hôte
virsh_ro() {
    timeout "${TIMEOUT}" virsh -r -c "${LIBVIRT_DEFAULT_URI:-qemu:///system}" "$@" 2>/dev/null
}

# Vérification que virsh est disponible
if ! command -v virsh &>/dev/null; then
    echo "UNKNOWN - virsh introuvable dans le PATH (libvirt-clients non installé)"
    exit "${UNKNOWN}"
fi

# Vérification que libvirtd est accessible
if ! liste_vms=$(virsh_ro list --all); then
    echo "CRITICAL - Impossible de se connecter à libvirtd (service arrêté ou permissions insuffisantes)"
    exit "${CRITICAL}"
fi

# Surveillance d'une VM spécifique
if [[ -n "${NOM_VM}" ]]; then
    # Vérification de l'existence de la VM
    statut_vm=$(virsh_ro domstate "${NOM_VM}" | head -1)

    if [[ -z "${statut_vm}" ]]; then
        echo "CRITICAL - La VM '${NOM_VM}' n'existe pas dans libvirt"
        exit "${CRITICAL}"
    fi

    case "${statut_vm}" in
        running)
            echo "OK - VM '${NOM_VM}' est en cours d'exécution | 'vms_running'=1 'vms_stopped'=0 'vms_paused'=0"
            exit "${OK}"
            ;;
        paused)
            echo "WARNING - VM '${NOM_VM}' est en pause | 'vms_running'=0 'vms_stopped'=0 'vms_paused'=1"
            exit "${WARNING}"
            ;;
        "shut off")
            echo "CRITICAL - VM '${NOM_VM}' est arrêtée (état : shut off) | 'vms_running'=0 'vms_stopped'=1 'vms_paused'=0"
            exit "${CRITICAL}"
            ;;
        *)
            echo "CRITICAL - VM '${NOM_VM}' dans un état inattendu : '${statut_vm}' | 'vms_running'=0 'vms_stopped'=0 'vms_paused'=0"
            exit "${CRITICAL}"
            ;;
    esac
fi

# Surveillance de toutes les VMs
vms_running=0
vms_stopped=0
vms_paused=0
vms_other=0
vms_plantees=0
vms_problemes=()

while IFS= read -r ligne; do
    [[ -z "${ligne}" ]] && continue
    # « Id  Nom  État » : deux espaces au moins séparent les colonnes, un nom peut en contenir
    [[ "${ligne}" =~ ^\ *(-|[0-9]+)\ +(.*[^\ ])\ \ +([a-z][a-z\ ]*[a-z])\ *$ ]] || continue
    nom="${BASH_REMATCH[2]}"
    statut="${BASH_REMATCH[3]}"

    case "${statut}" in
        running)
            vms_running=$(( vms_running + 1 ))
            ;;
        paused)
            vms_paused=$(( vms_paused + 1 ))
            vms_problemes+=("${nom} [en pause]")
            ;;
        "shut off")
            vms_stopped=$(( vms_stopped + 1 ))
            ;;
        crashed)
            vms_plantees=$(( vms_plantees + 1 ))
            vms_problemes+=("${nom} [plantée]")
            ;;
        *)
            vms_other=$(( vms_other + 1 ))
            vms_problemes+=("${nom} [${statut}]")
            ;;
    esac
done < <(tail -n +3 <<< "${liste_vms}")

perfdata="'vms_running'=${vms_running} 'vms_stopped'=${vms_stopped} 'vms_paused'=${vms_paused}"

# Évaluation du résultat
if [[ "${vms_plantees}" -gt 0 ]]; then
    echo "CRITICAL - KVM : ${vms_plantees} VM(s) plantée(s) : $(printf '%s, ' "${vms_problemes[@]}" | sed 's/, $//') | ${perfdata}"
    exit "${CRITICAL}"
fi
if [[ "${vms_paused}" -gt 0 ]] || [[ "${vms_other}" -gt 0 ]]; then
    liste_problemes=$(printf '%s, ' "${vms_problemes[@]}" | sed 's/, $//')
    echo "WARNING - KVM : ${vms_running} VM(s) active(s), ${vms_stopped} arrêtée(s), problèmes : ${liste_problemes} | ${perfdata}"
    exit "${WARNING}"
fi

echo "OK - KVM/libvirt : ${vms_running} VM(s) en cours, ${vms_stopped} arrêtée(s), ${vms_paused} en pause | ${perfdata}"
exit "${OK}"
