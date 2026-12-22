#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kvm_numa.sh
# Description : Contrôle le placement NUMA des domaines d'un hyperviseur KVM :
#               mémoire d'un domaine éclatée entre nœuds, vCPU qui tournent
#               loin de leur mémoire, nœud saturé sous un domaine épinglé
#               (numatune strict) et accès mémoire distants de l'hôte
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_kvm_numa.sh [-U <uri>] [-d <regex>] [-x <regex>]
#               [-l <local_pct>] [-m <miss_pct>] [-f <libre_pct>]
#               [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, en root (sudo) : la répartition
# de la mémoire d'un processus QEMU (/proc/<pid>/numa_maps) n'est lisible que
# par son propriétaire et root.
#
# Sur un hôte à plusieurs sockets, un accès mémoire distant coûte 30 à 100 %
# de latence en plus. Un domaine qui tient dans un nœud mais dont la mémoire
# s'est éparpillée (démarrage sans numatune, migration, ballon) perd ce
# temps à chaque défaut de cache, sans que rien ne le montre dans l'invité.
#
# Contrôles (hôte mono-nœud : OK immédiat, rien à placer) :
#   - domaine tenant dans un nœud dont moins de -l % de la mémoire est sur
#     son nœud principal (défaut 80)              → WARNING ; sauf répartition
#     voulue : numatune interleave, nodeset de plusieurs nœuds, topologie
#     NUMA présentée à l'invité
#   - vCPU d'un tel domaine exécutés hors du nœud principal en majorité
#                                                 → WARNING
#   - nœud imposé par numatune mode="strict" avec moins de -f % de mémoire
#     libre (défaut 5)                            → CRITICAL : le domaine ne
#     peut pas déborder ailleurs, l'OOM killer le choisira
#   - accès alloués hors du nœud voulu (numa_miss) ≥ -m % des allocations
#     depuis le contrôle précédent (défaut 10)    → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Hôte bi-socket, tolérance de 90 % de mémoire locale :
#   sudo ./check_kvm_numa.sh -l 90
#
#   --- Intégration NRPE ---
#   command[check_kvm_numa]=sudo /usr/lib/nagios/plugins/check_kvm_numa.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_kvm_numa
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
local_min=80
miss_max=10
libre_min=5

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -l  Part minimale de la mémoire d'un domaine sur son nœud principal, en % (défaut 80)
  -m  Allocations hors du nœud voulu (numa_miss) avant WARNING, en % (défaut 10)
  -f  Mémoire libre minimale d'un nœud imposé en mode strict, en % (défaut 5)
AIDE
}

while getopts "U:d:x:t:l:m:f:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        l) local_min="$OPTARG" ;;
        m) miss_max="$OPTARG" ;;
        f) libre_min="$OPTARG" ;;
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

prefixe="NUMA $(uname -n)"
noeuds=()
for n in /sys/devices/system/node/node[0-9]*; do
    [[ -d "$n" ]] && noeuds+=("${n##*node}")
done
if (( ${#noeuds[@]} <= 1 )); then
    echo "OK - ${prefixe} : un seul nœud NUMA, aucun placement à contrôler | 'noeuds'=${#noeuds[@]};;;0"
    exit $OK
fi
(( EUID == 0 )) || { echo "UNKNOWN - ${prefixe} : à lancer en root (numa_maps des processus QEMU)"; exit $UNKNOWN; }

fichier_etat="/var/tmp/check_kvm_numa_$(id -u).etat"
# Relevé précédent (compteurs cumulés) : « clé valeur » par ligne, la clé
# _horodatage donnant l'instant du relevé
declare -A ancien=() nouveau=()
[[ -r "$fichier_etat" ]] && while read -r cle valeur; do [[ -n "$cle" ]] && ancien[$cle]=$valeur; done < "$fichier_etat"
maintenant=$(date +%s)
ecart=0
[[ "${ancien[_horodatage]:-}" =~ ^[0-9]+$ ]] && ecart=$((maintenant - ancien[_horodatage]))

# Enregistre le relevé courant pour le contrôle suivant
ecrire_etat() {
    local cle
    nouveau[_horodatage]=$maintenant
    for cle in "${!nouveau[@]}"; do printf '%s %s\n' "$cle" "${nouveau[$cle]}"; done > "${fichier_etat}.$$" 2>/dev/null && mv -f "${fichier_etat}.$$" "$fichier_etat" 2>/dev/null
}

# Différence d'un compteur depuis le relevé précédent, rangée dans la
# variable nommée $1 (vide si inconnue, ou si le compteur est revenu en
# arrière : domaine redémarré) ; hors sous-shell pour garder « nouveau »
delta() {
    local _d_var=$1 _d_cle=$2 _d_val=$3
    nouveau[$_d_cle]=$_d_val
    printf -v "$_d_var" '%s' ""
    [[ -z "${ancien[$_d_cle]:-}" ]] && return 0
    (( _d_val >= ancien[$_d_cle] )) && printf -v "$_d_var" '%s' $((_d_val - ancien[$_d_cle]))
    return 0
}

# Mémoire totale et libre de chaque nœud (Kio), et nœud de chaque processeur
declare -A mem_noeud=() libre_noeud=() noeud_cpu=()
for n in "${noeuds[@]}"; do
    mem_noeud[$n]=$(awk '/MemTotal:/ { print $4 }' "/sys/devices/system/node/node${n}/meminfo")
    libre_noeud[$n]=$(awk '/MemFree:/ { print $4 }' "/sys/devices/system/node/node${n}/meminfo")
    for c in /sys/devices/system/node/node${n}/cpu[0-9]*; do
        [[ -d "$c" ]] && noeud_cpu[${c##*cpu}]=$n
    done
done

# Accès hors du nœud voulu, tous nœuds confondus, depuis le contrôle précédent
total_hit=0; total_miss=0
for n in "${noeuds[@]}"; do
    total_hit=$(( total_hit + $(awk '/^numa_hit/ { print $2 }' "/sys/devices/system/node/node${n}/numastat") ))
    total_miss=$(( total_miss + $(awk '/^numa_miss/ { print $2 }' "/sys/devices/system/node/node${n}/numastat") ))
done
delta d_hit numa_hit "$total_hit"
delta d_miss numa_miss "$total_miss"
miss_pct=""
if [[ -n "$d_hit" && -n "$d_miss" ]] && (( d_hit + d_miss > 0 )); then
    miss_pct=$(( d_miss * 100 / (d_hit + d_miss) ))
    (( miss_pct >= miss_max )) && signaler $WARNING "${miss_pct} % des allocations servies hors du nœud demandé depuis le contrôle précédent (numa_miss)"
fi
ecrire_etat

choisir_domaines actifs
nb_controles=0
pire_local=100
for dom in "${domaines[@]}"; do
    pid=$(pid_qemu "$dom")
    [[ -n "$pid" && -r "/proc/${pid}/numa_maps" ]] || continue
    # Pages de chaque nœud : champs « N<n>=<pages> » × kernelpagesize_kB
    repartition=$(awk '{ t = 4; for (i = 1; i <= NF; i++) if ($i ~ /^kernelpagesize_kB=/) { split($i, a, "="); t = a[2] }
                         for (i = 1; i <= NF; i++) if ($i ~ /^N[0-9]+=/) { split(substr($i, 2), b, "="); kio[b[1]] += b[2] * t } }
                   END { for (n in kio) print n, kio[n] }' "/proc/${pid}/numa_maps" 2>/dev/null)
    [[ -z "$repartition" ]] && continue
    total=0; principal=""; max=0
    while read -r n kio; do
        total=$(( total + kio ))
        (( kio > max )) && { max=$kio; principal=$n; }
    done <<< "$repartition"
    (( total == 0 )) && continue

    vs_doux xml dumpxml "$dom" || { illisible "$dom" "$xml"; continue; }
    numatune=$(sed -n '/<numatune>/,/<\/numatune>/p' <<< "$xml")
    # Domaine épinglé en strict : contrôle de la mémoire libre des nœuds imposés
    if grep -qE "<memory mode=['\"]strict['\"]" <<< "$numatune"; then
        jeu=$(attribut_xml "$numatune" memory nodeset)
        for n in $(awk -v RS=, '{ if ($0 ~ /-/) { split($0, a, "-"); for (i = a[1]; i <= a[2]; i++) print i } else print $0 }' <<< "$jeu"); do
            [[ -n "${mem_noeud[$n]:-}" ]] || continue
            pct=$(( libre_noeud[$n] * 100 / mem_noeud[$n] ))
            (( pct < libre_min )) && signaler $CRITICAL "${dom} épinglé en strict sur le nœud ${n}, libre à ${pct} % seulement (OOM sans débordement possible)"
        done
    fi

    # Domaine plus grand qu'un nœud : l'éclatement est inévitable ; réparti
    # exprès (interleave, nodeset multi-nœuds, topologie NUMA dans l'invité) :
    # rien à reprocher
    (( total > mem_noeud[$principal] * 9 / 10 )) && continue
    grep -qE "<memory mode=['\"]interleave['\"]" <<< "$numatune" && continue
    jeu=$(attribut_xml "$numatune" memory nodeset)
    [[ "$jeu" =~ [,-] ]] && continue
    (( $(grep -c '<cell ' <<< "$xml") > 1 )) && continue
    nb_controles=$(( nb_controles + 1 ))
    part=$(( max * 100 / total ))
    (( part < pire_local )) && pire_local=$part
    if (( part < local_min )); then
        detail=$(sort -n <<< "$repartition" | awk -v t="$total" '{ printf "%sN%s %d %%", (NR > 1 ? ", " : ""), $1, $2 * 100 / t }')
        signaler $WARNING "${dom} : ${part} % de sa mémoire sur le nœud ${principal} (${detail})"
    fi
    # Dernier processeur de chaque thread vCPU (« CPU n/KVM »), champ 39 de stat
    loin=0; vcpus=0
    for t in /proc/${pid}/task/*; do
        grep -q '^CPU [0-9]*/KVM' "$t/comm" 2>/dev/null || continue
        cpu=$(awk '{ sub(/^.*\) /, ""); print $37 }' "$t/stat" 2>/dev/null)
        vcpus=$(( vcpus + 1 ))
        [[ -n "$cpu" && "${noeud_cpu[$cpu]:-}" != "$principal" ]] && loin=$(( loin + 1 ))
    done
    (( vcpus > 0 && loin * 2 > vcpus )) && signaler $WARNING "${dom} : ${loin}/${vcpus} vCPU exécutés hors du nœud ${principal} qui porte sa mémoire"
done

perfdata="'noeuds'=${#noeuds[@]};;;0 'domaines_controles'=${nb_controles};;;0 'pire_part_locale'=${pire_local}%;${local_min}:;;0;100${miss_pct:+ 'numa_miss'=${miss_pct}%;${miss_max};;0;100}"
texte_ok="${#noeuds[@]} nœuds, ${nb_controles} domaine(s) contrôlé(s), pire part locale ${pire_local} %"
[[ -n "$miss_pct" ]] && texte_ok+=", ${miss_pct} % d'allocations hors nœud"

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
