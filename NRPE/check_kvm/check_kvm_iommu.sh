#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kvm_iommu.sh
# Description : Vérifie que les périphériques PCI confiés aux domaines
#               (passthrough VFIO) peuvent l'être : IOMMU actif, module
#               vfio-pci, périphérique présent, pilote attendu et groupe
#               IOMMU entièrement libéré
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_kvm_iommu.sh [-U <uri>] [-d <regex>] [-x <regex>]
#               [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# Un domaine avec un GPU, une carte réseau SR-IOV ou un contrôleur NVMe en
# passthrough tourne sans souci… jusqu'à son prochain démarrage. Entre-temps
# une mise à jour du noyau a perdu intel_iommu=on, un pilote de l'hôte a
# repris la carte, ou une carte voisine est entrée dans le même groupe
# IOMMU : le démarrage échoue (« group is not viable »), souvent après un
# redémarrage de l'hôte, la nuit.
#
# Contrôles (domaines actifs et arrêtés ; aucun <hostdev> : OK) :
#   - IOMMU inactif (/sys/kernel/iommu_groups vide)  → CRITICAL
#   - module vfio-pci absent                         → CRITICAL
#   - périphérique absent de l'hôte (carte retirée,
#     VF SR-IOV non recréée)                         → CRITICAL
#   - domaine actif : périphérique non lié à vfio-pci → CRITICAL
#   - domaine arrêté en managed="no" : périphérique
#     non lié à vfio-pci                             → autostart CRITICAL,
#     sinon WARNING (libvirt ne le détachera pas lui-même)
#   - autre périphérique du même groupe IOMMU lié à
#     un pilote de l'hôte (hors ponts PCI)           → autostart CRITICAL,
#     sinon WARNING (« group is not viable »)
#   - périphérique confié à plusieurs domaines actifs → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Hôte avec GPU en passthrough :
#   ./check_kvm_iommu.sh
#
#   --- Intégration NRPE ---
#   command[check_kvm_iommu]=/usr/lib/nagios/plugins/check_kvm_iommu.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_kvm_iommu
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

uri="qemu:///system"
filtre=""
exclusion=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
AIDE
}

while getopts "U:d:x:t:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v virsh >/dev/null 2>&1 || { echo "UNKNOWN - virsh introuvable (paquet libvirt-clients)"; exit $UNKNOWN; }
prefixe="libvirt ${uri}"

# Lance virsh et range sa sortie dans la variable nommée $1 ; appelée hors
# sous-shell pour que son exit termine la sonde quand le démon ne répond pas.
# LC_ALL=C.UTF-8 : virsh traduit états et messages, la sonde lit l'anglais ;
# UTF-8 et non C, sans quoi virsh mutile les noms accentués (\xff)
vs() {
    local _vs_var=$1 _vs_sortie _vs_rc
    shift
    _vs_sortie=$(LC_ALL=C.UTF-8 timeout -k 5 "$delai" virsh -q -c "$uri" "$@" 2>&1)
    _vs_rc=$?
    if (( _vs_rc == 124 || _vs_rc == 137 )); then
        echo "CRITICAL - ${prefixe} : virsh $1 sans réponse en ${delai} s (démon libvirt bloqué)"
        exit $CRITICAL
    elif (( _vs_rc != 0 )); then
        echo "CRITICAL - ${prefixe} : virsh $1 en échec ($(grep -m1 . <<< "$_vs_sortie" | sed -E 's/^error: *//' | cut -c1-160))"
        exit $CRITICAL
    fi
    printf -v "$_vs_var" '%s' "$_vs_sortie"
}

# (variables internes préfixées : « local sortie » masquerait la variable
# du même nom de l'appelant, et printf -v écrirait dans la copie locale)

# Variante non fatale, pour une commande propre à un domaine : sortie dans
# la variable nommée $1, code retour de virsh rendu (124 = délai dépassé)
vs_doux() {
    local _vs_var=$1 _vs_sortie _vs_rc
    shift
    _vs_sortie=$(LC_ALL=C.UTF-8 timeout -k 5 "$delai" virsh -q -c "$uri" "$@" 2>&1)
    _vs_rc=$?
    printf -v "$_vs_var" '%s' "$_vs_sortie"
    return $_vs_rc
}

# Première ligne d'un message d'erreur virsh, sans le préfixe « error: »
erreur_virsh() {
    grep -m1 . <<< "$1" | sed -E 's/^error: *//' | cut -c1-160
}

# Remplit le tableau « domaines » : domaines actifs ($1 = actifs) ou tous
# ($1 = tous), filtrés par l'expression -d et l'exclusion -x
choisir_domaines() {
    local _liste _nom
    if [[ "$1" == "tous" ]]; then
        vs _liste list --all --name
    else
        vs _liste list --name
    fi
    domaines=()
    while IFS= read -r _nom; do
        [[ -z "$_nom" ]] && continue
        [[ -n "$filtre" && ! "$_nom" =~ $filtre ]] && continue
        [[ -n "$exclusion" && "$_nom" =~ $exclusion ]] && continue
        domaines+=("$_nom")
    done <<< "$_liste"
}

# Lit « domstats » (format clé=valeur, non traduit) dans le tableau
# associatif « stats », indexé « domaine:clé »
lire_domstats() {
    local _ds_sortie _ds_ligne _ds_dom=""
    vs _ds_sortie domstats "$@" "${domaines[@]}"
    while IFS= read -r _ds_ligne; do
        if [[ "$_ds_ligne" =~ ^Domain:\ \'(.*)\'$ ]]; then
            _ds_dom=${BASH_REMATCH[1]}
        elif [[ "$_ds_ligne" =~ ^[[:space:]]+([^=]+)=(.*)$ ]]; then
            stats["${_ds_dom}:${BASH_REMATCH[1]}"]=${BASH_REMATCH[2]}
        fi
    done <<< "$_ds_sortie"
}
etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    if (( $1 == UNKNOWN )); then
        (( etat == OK )) && etat=$UNKNOWN
    elif (( etat == UNKNOWN || $1 > etat )); then
        etat=$1
    fi
    problemes+=("$2")
}

# Domaine illisible : signalé, sauf s'il vient de s'arrêter ou de disparaître
illisible() {
    grep -qiE 'domain is not running|failed to get domain|domain not found|no domain with' <<< "$2" && return
    signaler $UNKNOWN "${1} illisible ($(erreur_virsh "${2:-pas de réponse de libvirt}"))"
}

prefixe="IOMMU $(uname -n)"
groupes=$(find /sys/kernel/iommu_groups -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)

# Pilote lié à un périphérique PCI (vide si aucun)
pilote() { [[ -e "/sys/bus/pci/devices/$1/driver" ]] && basename "$(readlink -f "/sys/bus/pci/devices/$1/driver")"; }

choisir_domaines tous
vs actifs list --name
vs autostart list --all --autostart --name
declare -A proprietaire=()
nb_hostdev=0
niveau_global=$WARNING
for dom in "${domaines[@]}"; do
    vs_doux xml dumpxml --inactive "$dom" || { illisible "$dom" "$xml"; continue; }
    grep -q "<hostdev .*type=['\"]pci['\"]" <<< "$xml" || continue
    actif=0; grep -qxF -- "$dom" <<< "$actifs" && actif=1
    auto=0; grep -qxF -- "$dom" <<< "$autostart" && auto=1
    niveau_arrete=$WARNING; (( auto == 1 )) && niveau_arrete=$CRITICAL
    (( actif || auto )) && niveau_global=$CRITICAL
    # Un bloc <hostdev> par ligne : mode géré et adresse source
    while IFS= read -r bloc; do
        gere=$(grep -oE "managed=['\"](yes|no)['\"]" <<< "$bloc" | grep -oE 'yes|no')
        source=$(grep -oE '<source>.*</source>' <<< "$bloc")
        d=$(grep -oE "domain=['\"]0x[0-9a-fA-F]+['\"]" <<< "$source" | grep -oE '0x[0-9a-fA-F]+')
        b=$(grep -oE "bus=['\"]0x[0-9a-fA-F]+['\"]" <<< "$source" | grep -oE '0x[0-9a-fA-F]+')
        s=$(grep -oE "slot=['\"]0x[0-9a-fA-F]+['\"]" <<< "$source" | grep -oE '0x[0-9a-fA-F]+')
        f=$(grep -oE "function=['\"]0x[0-9a-fA-F]+['\"]" <<< "$source" | grep -oE '0x[0-9a-fA-F]+')
        [[ -z "$b" || -z "$s" ]] && continue
        adresse=$(printf '%04x:%02x:%02x.%x' "${d:-0}" "$b" "$s" "${f:-0}")
        nb_hostdev=$(( nb_hostdev + 1 ))
        if [[ ! -e "/sys/bus/pci/devices/${adresse}" ]]; then
            signaler "$( (( actif || auto )) && echo $CRITICAL || echo $WARNING )" "${dom} : périphérique ${adresse} absent de l'hôte"
            continue
        fi
        nom=$(lspci -s "$adresse" 2>/dev/null | cut -d' ' -f2- | cut -c1-50)
        p=$(pilote "$adresse")
        if (( actif == 1 )); then
            [[ "$p" != "vfio-pci" ]] && signaler $CRITICAL "${dom} actif mais ${adresse} (${nom}) lié à ${p:-aucun pilote}, pas à vfio-pci"
            if [[ -n "${proprietaire[$adresse]:-}" ]]; then
                signaler $CRITICAL "${adresse} confié à la fois à ${proprietaire[$adresse]} et ${dom}"
            fi
            proprietaire[$adresse]=$dom
        else
            [[ "$gere" == "no" && "$p" != "vfio-pci" ]] && signaler $niveau_arrete "${dom} (arrêté, managed=no) : ${adresse} (${nom}) lié à ${p:-aucun pilote}, démarrage impossible"
        fi
        # Voisins du groupe IOMMU : tous doivent être libres (vfio-pci, pci-stub, sans pilote) ou des ponts
        if [[ -e "/sys/bus/pci/devices/${adresse}/iommu_group" ]]; then
            for voisin in /sys/bus/pci/devices/${adresse}/iommu_group/devices/*; do
                v=$(basename "$voisin")
                [[ "$v" == "$adresse" ]] && continue
                classe=$(cat "/sys/bus/pci/devices/${v}/class" 2>/dev/null)
                [[ "$classe" == 0x0604* || "$classe" == 0x0600* ]] && continue
                pv=$(pilote "$v")
                case $pv in
                    ""|vfio-pci|pci-stub) ;;
                    *) signaler "$( (( actif )) && echo $WARNING || echo $niveau_arrete )" "${dom} : ${v} ($(lspci -s "$v" 2>/dev/null | cut -d' ' -f2- | cut -c1-40)) du même groupe IOMMU que ${adresse} est lié à ${pv} (« group is not viable » au démarrage)" ;;
                esac
            done
        fi
    done < <(tr -d '\n' <<< "$xml" | grep -oE "<hostdev [^>]*type=['\"]pci['\"][^>]*>.*?</hostdev>" | sed 's#</hostdev>#</hostdev>\n#g' | grep '<hostdev' | sed 's/^.*<hostdev /<hostdev /')
done

if (( nb_hostdev > 0 )); then
    (( groupes == 0 )) && signaler $niveau_global "IOMMU inactif (aucun groupe : intel_iommu=on ou amd_iommu manquant, ou désactivé dans le BIOS) pour ${nb_hostdev} périphérique(s) en passthrough"
    [[ -d /sys/bus/pci/drivers/vfio-pci ]] || find "/lib/modules/$(uname -r)" -name "vfio-pci.ko*" 2>/dev/null | grep -q . || grep -q "/vfio-pci.ko" "/lib/modules/$(uname -r)/modules.builtin" 2>/dev/null || signaler $niveau_global "module vfio-pci introuvable"
fi

perfdata="'peripheriques_passthrough'=${nb_hostdev};;;0 'groupes_iommu'=${groupes};;;0"
if (( nb_hostdev == 0 )); then
    texte_ok="aucun périphérique PCI en passthrough ($( (( groupes > 0 )) && echo "IOMMU actif, ${groupes} groupes" || echo "IOMMU inactif"))"
else
    texte_ok="${nb_hostdev} périphérique(s) PCI en passthrough prêt(s), IOMMU actif (${groupes} groupes)"
fi

if (( etat != OK )); then
    etiquette="WARNING"
    (( etat == CRITICAL )) && etiquette="CRITICAL"
    (( etat == UNKNOWN )) && etiquette="UNKNOWN"
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "${etiquette} - ${prefixe} : ${detail% / }${perfdata:+ | ${perfdata}}"
    exit $etat
fi
echo "OK - ${prefixe} : ${texte_ok}${perfdata:+ | ${perfdata}}"
exit $OK
