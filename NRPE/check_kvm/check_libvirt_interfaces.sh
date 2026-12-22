#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_interfaces.sh
# Description : Contrôle les interfaces réseau virtuelles des domaines
#               libvirt : interface tap disparue ou détachée de son pont,
#               lien coupé, paquets perdus ou en erreur, débit
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_libvirt_interfaces.sh [-U <uri>] [-d <regex>]
#               [-x <regex>] [-w <pertes_min>] [-c <pertes_min>]
#               [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# Redémarrer un réseau libvirt (net-destroy / net-start, ou un pare-feu qui
# recrée le pont) recrée le pont… sans y raccrocher les interfaces tap des
# domaines en marche : ils restent « up », leur lien aussi, et plus aucun
# paquet ne passe. Seul le pont maître de chaque tap le montre.
#
# Contrôles, par interface des domaines actifs :
#   - interface tap absente de l'hôte              → CRITICAL
#   - tap sans pont maître, ou rattachée à un autre pont que celui de sa
#     configuration (réseau redémarré)             → CRITICAL
#   - lien désactivé (virsh domif-setlink … down)  → WARNING
#   - paquets perdus ou en erreur, réception et émission, ≥ -w / -c par
#     minute (défaut 10 / 600) entre deux contrôles
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tous les domaines :
#   ./check_libvirt_interfaces.sh
#
#   --- Intégration NRPE ---
#   command[check_libvirt_interfaces]=/usr/lib/nagios/plugins/check_libvirt_interfaces.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_interfaces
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
pertes_warning=10
pertes_critical=600

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -w  Paquets perdus ou en erreur par minute avant WARNING (défaut 10)
  -c  Paquets perdus ou en erreur par minute avant CRITICAL (défaut 600)
AIDE
}

while getopts "U:d:x:t:w:c:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        w) pertes_warning="$OPTARG" ;;
        c) pertes_critical="$OPTARG" ;;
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

fichier_etat="/var/tmp/check_libvirt_interfaces_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "$uri").etat"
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

choisir_domaines actifs
declare -A stats=()
(( ${#domaines[@]} > 0 )) && lire_domstats --interface

nb=0; debit=0; pire=0; perf=""
for dom in "${domaines[@]}"; do
    vs_doux xml dumpxml "$dom" || { illisible "$dom" "$xml"; continue; }
    # Un bloc <interface> par ligne
    blocs=$(tr -d '\n' <<< "$xml" | sed 's#</interface>#</interface>\n#g' | grep -oE "<interface type=['\"][a-z]+['\"].*</interface>$")
    while IFS= read -r bloc; do
        [[ -z "$bloc" ]] && continue
        type=$(grep -oE "^<interface type=['\"][a-z]+" <<< "$bloc" | grep -oE '[a-z]+$')
        tap=$(attribut_xml "$bloc" target dev)
        pont=$(attribut_xml "$bloc" source bridge)
        lien=$(attribut_xml "$bloc" link state)
        mac=$(attribut_xml "$bloc" mac address)
        [[ -z "$tap" ]] && continue
        nb=$(( nb + 1 ))
        nom="${dom}/${tap}"
        if [[ ! -e "/sys/class/net/${tap}" ]]; then
            signaler $CRITICAL "${nom} (${mac}) : interface absente de l'hôte"
            continue
        fi
        if [[ "$type" == "network" || "$type" == "bridge" ]] && [[ -n "$pont" ]]; then
            maitre=""
            [[ -e "/sys/class/net/${tap}/master" ]] && maitre=$(basename "$(readlink -f "/sys/class/net/${tap}/master")")
            if [[ -z "$maitre" ]]; then
                # Pont Open vSwitch : la tap est un port du commutateur, sans maître noyau
                if ! { command -v ovs-vsctl >/dev/null 2>&1 && ovs-vsctl port-to-br "$tap" >/dev/null 2>&1; }; then
                    signaler $CRITICAL "${nom} détachée de son pont ${pont} (réseau redémarré sans les domaines ?) : plus aucun paquet ne passe"
                fi
            elif [[ "$maitre" != "$pont" ]]; then
                signaler $CRITICAL "${nom} rattachée à ${maitre} au lieu de ${pont}"
            fi
        fi
        [[ "$lien" == "down" ]] && signaler $WARNING "${nom} : lien désactivé (domif-setlink down)"
    done <<< "$blocs"

    n=${stats["${dom}:net.count"]:-0}
    for (( i = 0; i < n; i++ )); do
        p="${dom}:net.${i}"
        tap=${stats["${p}.name"]:-}
        [[ -z "$tap" ]] && continue
        total=$(( ${stats["${p}.rx.drop"]:-0} + ${stats["${p}.tx.drop"]:-0} + ${stats["${p}.rx.errs"]:-0} + ${stats["${p}.tx.errs"]:-0} ))
        octets=$(( ${stats["${p}.rx.bytes"]:-0} + ${stats["${p}.tx.bytes"]:-0} ))
        delta dp "${dom}/${tap}.pertes" "$total"
        delta db "${dom}/${tap}.octets" "$octets"
        [[ -n "$dp" ]] && (( ecart > 0 )) || continue
        par_minute=$(( dp * 60 / ecart ))
        [[ -n "$db" ]] && debit=$(( debit + db / ecart ))
        (( par_minute > pire )) && pire=$par_minute
        detail="réception ${stats["${p}.rx.drop"]:-0} perdus/${stats["${p}.rx.errs"]:-0} erreurs, émission ${stats["${p}.tx.drop"]:-0}/${stats["${p}.tx.errs"]:-0} depuis le démarrage"
        if (( par_minute >= pertes_critical )); then
            signaler $CRITICAL "${dom}/${tap} : ${par_minute} paquets perdus ou en erreur par minute (${detail})"
        elif (( par_minute >= pertes_warning )); then
            signaler $WARNING "${dom}/${tap} : ${par_minute} paquets perdus ou en erreur par minute (${detail})"
        fi
        perf+=" '$(tr -c 'a-zA-Z0-9_.-' '_' <<< "${dom}_${tap}" | sed 's/_$//')_pertes'=${par_minute};${pertes_warning};${pertes_critical};0"
    done
done
ecrire_etat

prefixe="Interfaces libvirt ${uri}"
perfdata="'interfaces'=${nb};;;0 'debit'=${debit}B/s;;;0 'pire_pertes'=${pire};${pertes_warning};${pertes_critical};0${perf}"
texte_ok="${nb} interface(s) rattachée(s) à leur pont, $(( debit / 1024 )) Kio/s, pire ${pire} paquet(s) perdu(s) par minute"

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
