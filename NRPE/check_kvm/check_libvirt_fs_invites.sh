#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_fs_invites.sh
# Description : Mesure le remplissage des systèmes de fichiers à l'intérieur
#               des invités, depuis l'hyperviseur, par l'agent invité QEMU :
#               aucun agent de supervision ni accès réseau dans les machines
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_libvirt_fs_invites.sh [-U <uri>] [-d <regex>]
#               [-x <regex>] [-w <pct>] [-c <pct>] [-e <regex_montage>]
#               [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# Pratique pour les invités qu'on ne supervise pas de l'intérieur : appliances
# fermées, machines de clients, réseaux isolés. L'agent (qemu-guest-agent ≥
# 5.0, Linux ou Windows) donne point de montage, type, taille et place
# utilisée (guest-get-fsinfo, virsh guestinfo --filesystem).
#
# Contrôles, par système de fichiers des domaines actifs dont l'agent répond :
#   - occupation ≥ -w / -c % (défaut 85 / 95)
# Ignorés : types virtuels ou en lecture seule (tmpfs, squashfs, iso9660,
# overlay…), points de montage de -e. Domaine sans agent ou dont l'agent ne
# donne pas les tailles : compté, sans alerte (check_libvirt_agent s'en charge).
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   En ignorant les volumes de sauvegarde des invités :
#   ./check_libvirt_fs_invites.sh -e '^/(backup|mnt)'
#
#   --- Intégration NRPE ---
#   command[check_libvirt_fs_invites]=/usr/lib/nagios/plugins/check_libvirt_fs_invites.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_fs_invites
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
fs_warning=85
fs_critical=95
exclure_montage=""
readonly TYPES_IGNORES='^(tmpfs|devtmpfs|squashfs|iso9660|udf|overlay|proc|sysfs|cgroup2?|ramfs|efivarfs|fuse\..*|nsfs|autofs)$'

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -w  Occupation avant WARNING, en % (défaut 85)
  -c  Occupation avant CRITICAL, en % (défaut 95)
  -e  Expression régulière des points de montage à ignorer
AIDE
}

while getopts "U:d:x:t:w:c:e:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        w) fs_warning="$OPTARG" ;;
        c) fs_critical="$OPTARG" ;;
        e) exclure_montage="$OPTARG" ;;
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

choisir_domaines actifs
nb_fs=0; nb_invites=0; sans_agent=0; pire=0; pire_nom=""; perf=""
for dom in "${domaines[@]}"; do
    if ! vs_doux info guestinfo "$dom" --filesystem; then
        sans_agent=$(( sans_agent + 1 ))
        continue
    fi
    declare -A fs=()
    while IFS= read -r ligne; do
        [[ "$ligne" =~ ^fs\.([0-9]+)\.(mountpoint|fstype|total-bytes|used-bytes|name)\ *:\ *(.*)$ ]] || continue
        fs["${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"]=${BASH_REMATCH[3]}
    done <<< "$info"
    n=$(awk -F': *' '/^fs.count/ { print $2 + 0 }' <<< "$info")
    vus=0
    for (( i = 0; i < ${n:-0}; i++ )); do
        total=${fs["${i}.total-bytes"]:-}
        utilise=${fs["${i}.used-bytes"]:-}
        montage=${fs["${i}.mountpoint"]:-?}
        [[ -z "$total" || -z "$utilise" ]] && continue
        (( total > 0 )) || continue
        [[ "${fs["${i}.fstype"]:-}" =~ $TYPES_IGNORES ]] && continue
        [[ -n "$exclure_montage" && "$montage" =~ $exclure_montage ]] && continue
        vus=$(( vus + 1 ))
        nb_fs=$(( nb_fs + 1 ))
        pct=$(( utilise * 100 / total ))
        libre=$(( (total - utilise) / 1048576 ))
        (( pct > pire )) && { pire=$pct; pire_nom="${dom}:${montage}"; }
        if (( pct >= fs_critical )); then
            signaler $CRITICAL "${dom}:${montage} plein à ${pct} % (${libre} Mio libres)"
        elif (( pct >= fs_warning )); then
            signaler $WARNING "${dom}:${montage} plein à ${pct} % (${libre} Mio libres)"
        fi
        [[ "$montage" == "/" ]] && etiquette_fs="${dom}_racine" || etiquette_fs="${dom}_${montage}"
        perf+=" '$(tr -c 'a-zA-Z0-9_.-' '_' <<< "$etiquette_fs" | sed 's/_\{2,\}/_/g; s/_$//')'=${pct}%;${fs_warning};${fs_critical};0;100"
    done
    unset fs
    (( vus > 0 )) && nb_invites=$(( nb_invites + 1 ))
done

(( nb_invites == 0 && ${#domaines[@]} > 0 )) && signaler $UNKNOWN "aucun système de fichiers lisible sur ${#domaines[@]} domaine(s) actif(s), agent invité absent ou muet"
prefixe="Systèmes de fichiers des invités ${uri}"
perfdata="'systemes_de_fichiers'=${nb_fs};;;0 'pire_occupation'=${pire}%;${fs_warning};${fs_critical};0;100${perf}"
texte_ok="${nb_fs} système(s) de fichiers dans ${nb_invites} invité(s), pire ${pire} %${pire_nom:+ (${pire_nom})}"
(( sans_agent > 0 )) && texte_ok+=", ${sans_agent} domaine(s) sans agent joignable"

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
