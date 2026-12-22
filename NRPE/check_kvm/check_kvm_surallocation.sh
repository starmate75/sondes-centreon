#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kvm_surallocation.sh
# Description : Mesure la surallocation d'un hyperviseur KVM : vCPU et mémoire
#               des domaines actifs face aux processeurs et à la RAM de
#               l'hôte, état après un redémarrage (domaines en autostart),
#               domaine plus large que l'hôte, processus QEMU en swap
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_kvm_surallocation.sh [-U <uri>] [-d <regex>]
#               [-x <regex>] [-w <ratio_vcpu>] [-c <ratio_vcpu>]
#               [-W <mem_pct>] [-C <mem_pct>] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# La surallocation n'est pas une faute en soi : c'est le contrat de la
# virtualisation. Ce qui casse, c'est de la découvrir au mauvais moment :
#   - le redémarrage de l'hôte relance tous les domaines en autostart, y
#     compris ceux qu'on avait arrêtés à la main pour faire de la place ;
#   - un domaine qui a plus de vCPU que l'hôte n'a de processeurs logiques
#     ne peut jamais avoir tous ses vCPU ordonnancés en même temps : ses
#     verrous tournants (spinlocks) s'effondrent ;
#   - la mémoire maximale des domaines (taille du ballon dégonflé) est ce
#     que les invités peuvent reprendre sans prévenir.
#
# Contrôles :
#   - vCPU actifs / processeurs logiques ≥ -w / -c (défaut 4 / 8)
#   - même rapport après redémarrage (actifs + autostart) ≥ -c → WARNING
#   - domaine avec plus de vCPU que de processeurs logiques → CRITICAL
#   - mémoire maximale des domaines actifs ≥ -W / -C % de la RAM de l'hôte
#     hors hugepages (défaut 100 / 130)
#   - même total après redémarrage ≥ -C % → WARNING
#   - processus QEMU partiellement en swap → WARNING (latence de page dans
#     l'invité, invisible depuis l'invité)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Hôte de bureautique virtuelle, surallocation CPU assumée :
#   ./check_kvm_surallocation.sh -w 6 -c 10
#
#   --- Intégration NRPE ---
#   command[check_kvm_surallocation]=/usr/lib/nagios/plugins/check_kvm_surallocation.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_kvm_surallocation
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
vcpu_warning=4
vcpu_critical=8
mem_warning=100
mem_critical=130

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -w  vCPU par processeur logique avant WARNING (défaut 4)
  -c  vCPU par processeur logique avant CRITICAL (défaut 8)
  -W  Mémoire maximale des domaines avant WARNING, en % de la RAM (défaut 100)
  -C  Mémoire maximale des domaines avant CRITICAL, en % de la RAM (défaut 130)
AIDE
}

while getopts "U:d:x:t:w:c:W:C:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        w) vcpu_warning="$OPTARG" ;;
        c) vcpu_critical="$OPTARG" ;;
        W) mem_warning="$OPTARG" ;;
        C) mem_critical="$OPTARG" ;;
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
# Valeur d'un attribut dans la première balise <balise ...> d'un extrait XML
attribut_xml() {
    local xml=$1 balise=$2 nom=$3
    grep -oE "<${balise}( [^>]*)?/?>" <<< "$xml" | head -1 | grep -oE " ${nom}=['\"][^'\"]*['\"]" | head -1 | sed -E "s/^ ${nom}=['\"]//; s/['\"]$//"
}

# Contenu texte de la première balise <balise>…</balise> d'un extrait XML
texte_xml() {
    grep -oE "<${2}( [^>]*)?>[^<]*</${2}>" <<< "$1" | head -1 | sed -E 's/^<[^>]*>//; s/<[^>]*>$//'
}

# Convertit une quantité libvirt (valeur + unité) en Kio
en_kio() {
    local valeur=$1 unite=${2:-KiB}
    case $unite in
        b|bytes) echo $((valeur / 1024)) ;;
        k|KiB) echo "$valeur" ;;
        KB) echo $((valeur * 1000 / 1024)) ;;
        M|MiB) echo $((valeur * 1024)) ;;
        MB) echo $((valeur * 1000000 / 1024)) ;;
        G|GiB) echo $((valeur * 1048576)) ;;
        GB) echo $((valeur * 1000000000 / 1024)) ;;
        T|TiB) echo $((valeur * 1073741824)) ;;
        *) echo "$valeur" ;;
    esac
}
# PID du processus QEMU d'un domaine, retrouvé par « -name guest=<nom>, » de
# sa ligne de commande (le fichier .pid de libvirt n'est lisible que par root)
pid_qemu() {
    local _motif
    _motif=$(sed 's/[][\.*^$+?(){}|/]/\\&/g' <<< "$1")
    pgrep -f -- "-name guest=${_motif//,/,,}(,| |$)" | head -1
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

prefixe="Surallocation $(uname -n)"
export LC_ALL=C
processeurs=$(nproc --all)
ram=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo)
huge=$(awk '/^Hugetlb:/ { print $2 }' /proc/meminfo)
ram_utile=$(( ram - ${huge:-0} ))

# Rapport a/b en texte « 2.35 »
rapport() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.2f", (b > 0 ? a / b : 0) }'; }

# Vrai si a ≥ b, seuils décimaux admis (-w 2.5)
atteint() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 >= b + 0) }'; }

choisir_domaines actifs
actifs=("${domaines[@]}")
declare -A stats=()
vcpu_actifs=0; mem_actifs=0; en_swap=()
if (( ${#actifs[@]} > 0 )); then
    lire_domstats --vcpu --balloon
    for dom in "${actifs[@]}"; do
        v=${stats["${dom}:vcpu.current"]:-0}
        m=${stats["${dom}:balloon.maximum"]:-0}
        vcpu_actifs=$(( vcpu_actifs + v ))
        mem_actifs=$(( mem_actifs + m ))
        (( v > processeurs )) && signaler $CRITICAL "${dom} a ${v} vCPU pour ${processeurs} processeurs logiques sur l'hôte"
        pid=$(pid_qemu "$dom")
        if [[ -n "$pid" ]]; then
            swap=$(awk '/^VmSwap:/ { print $2 }' "/proc/${pid}/status" 2>/dev/null)
            (( ${swap:-0} >= 10240 )) && en_swap+=("${dom} $(( swap / 1024 )) Mio")
        fi
    done
fi

# Domaines arrêtés qui repartiraient au redémarrage de l'hôte
vs autostart list --all --autostart --inactive --name
vcpu_reboot=$vcpu_actifs; mem_reboot=$mem_actifs; nb_relances=0
while IFS= read -r dom; do
    [[ -z "$dom" ]] && continue
    [[ -n "$filtre" && ! "$dom" =~ $filtre ]] && continue
    [[ -n "$exclusion" && "$dom" =~ $exclusion ]] && continue
    vs_doux xml dumpxml --inactive "$dom" || { illisible "$dom" "$xml"; continue; }
    v=$(texte_xml "$xml" vcpu)
    m=$(en_kio "$(texte_xml "$xml" memory)" "$(attribut_xml "$xml" memory unit)")
    vcpu_reboot=$(( vcpu_reboot + ${v:-0} ))
    mem_reboot=$(( mem_reboot + ${m:-0} ))
    nb_relances=$(( nb_relances + 1 ))
    (( ${v:-0} > processeurs )) && signaler $CRITICAL "${dom} (autostart) a ${v} vCPU pour ${processeurs} processeurs logiques sur l'hôte"
done <<< "$autostart"

r_vcpu=$(rapport "$vcpu_actifs" "$processeurs")
r_vcpu_reboot=$(rapport "$vcpu_reboot" "$processeurs")
p_mem=$(( mem_actifs * 100 / ram_utile ))
p_mem_reboot=$(( mem_reboot * 100 / ram_utile ))

if atteint "$r_vcpu" "$vcpu_critical"; then
    signaler $CRITICAL "${vcpu_actifs} vCPU actifs pour ${processeurs} processeurs logiques (${r_vcpu}:1)"
elif atteint "$r_vcpu" "$vcpu_warning"; then
    signaler $WARNING "${vcpu_actifs} vCPU actifs pour ${processeurs} processeurs logiques (${r_vcpu}:1)"
fi
(( nb_relances > 0 )) && atteint "$r_vcpu_reboot" "$vcpu_critical" && ! atteint "$r_vcpu" "$vcpu_critical" && signaler $WARNING "après redémarrage de l'hôte (${nb_relances} domaine(s) arrêté(s) en autostart) : ${vcpu_reboot} vCPU (${r_vcpu_reboot}:1)"

if (( p_mem >= mem_critical )); then
    signaler $CRITICAL "mémoire maximale des domaines actifs à ${p_mem} % de la RAM de l'hôte"
elif (( p_mem >= mem_warning )); then
    signaler $WARNING "mémoire maximale des domaines actifs à ${p_mem} % de la RAM de l'hôte"
fi
(( nb_relances > 0 && p_mem_reboot >= mem_critical && p_mem < mem_critical )) && signaler $WARNING "après redémarrage de l'hôte (${nb_relances} domaine(s) arrêté(s) en autostart) : mémoire des domaines à ${p_mem_reboot} % de la RAM"

if (( ${#en_swap[@]} > 0 )); then
    liste=$(printf '%s, ' "${en_swap[@]}")
    signaler $WARNING "processus QEMU en swap : ${liste%, }"
fi

perfdata="'vcpu_actifs'=${vcpu_actifs};;;0;${processeurs} 'rapport_vcpu'=${r_vcpu};${vcpu_warning};${vcpu_critical};0 'memoire_domaines'=${p_mem}%;${mem_warning};${mem_critical};0 'memoire_apres_redemarrage'=${p_mem_reboot}%;;;0 'domaines_actifs'=${#actifs[@]};;;0"
texte_ok="${#actifs[@]} domaine(s) actif(s), ${vcpu_actifs} vCPU pour ${processeurs} processeurs (${r_vcpu}:1), mémoire maximale à ${p_mem} % de la RAM ; après redémarrage ${r_vcpu_reboot}:1 et ${p_mem_reboot} %"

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
