#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_qemu_processus.sh
# Description : Contrôle les processus QEMU des domaines libvirt : mémoire
#               consommée au-delà de la RAM de l'invité (fuite de QEMU),
#               descripteurs de fichiers proches de la limite, threads
#               bloqués en attente non interruptible (stockage figé)
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_qemu_processus.sh [-U <uri>] [-d <regex>] [-x <regex>]
#               [-w <Mio>] [-c <Mio>] [-f <pct>] [-F <pct>] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, en root (sudo) : les
# descripteurs des processus QEMU ne sont lisibles que par leur
# propriétaire et par root.
#
# Un QEMU sain consomme la RAM de son invité plus quelques centaines de
# Mio (tampons des périphériques, cache des images qcow2, code). Au-delà,
# c'est une fuite : périphérique graphique, client SPICE, travaux de bloc
# répétés. Elle grossit jusqu'à ce que le noyau de l'hôte tue le plus gros
# processus : un domaine entier. Les descripteurs s'épuisent sur les
# domaines aux dizaines de disques et d'interfaces multi-files, ou par
# fuite : le prochain branchement à chaud échoue (« Too many open files »).
# Un thread en état D sur deux contrôles d'affilée attend une E/S qui ne
# revient pas : NFS ou iSCSI perdu, l'invité est figé.
#
# Contrôles, par domaine actif :
#   - mémoire de QEMU (RSS + pages énormes) au-delà de la RAM maximale de
#     l'invité ≥ -w / -c Mio (défaut 1024 / 4096)
#   - descripteurs ouverts ≥ -f / -F % de la limite (défaut 80 / 95)
#   - thread en état D sur deux contrôles successifs   → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Domaines GPU ou SPICE, à surconsommation normale plus forte :
#   sudo ./check_qemu_processus.sh -w 2048 -c 8192
#
#   --- Intégration NRPE ---
#   command[check_qemu_processus]=sudo /usr/lib/nagios/plugins/check_qemu_processus.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_qemu_processus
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
surplus_warning=1024
surplus_critical=4096
fd_warning=80
fd_critical=95

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -w  Mémoire de QEMU au-delà de celle de l'invité avant WARNING, en Mio (défaut 1024)
  -c  Mémoire de QEMU au-delà de celle de l'invité avant CRITICAL, en Mio (défaut 4096)
  -f  Descripteurs ouverts avant WARNING, en % de la limite (défaut 80)
  -F  Descripteurs ouverts avant CRITICAL, en % de la limite (défaut 95)
AIDE
}

while getopts "U:d:x:t:w:c:f:F:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        w) surplus_warning="$OPTARG" ;;
        c) surplus_critical="$OPTARG" ;;
        f) fd_warning="$OPTARG" ;;
        F) fd_critical="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

(( EUID == 0 )) || { echo "UNKNOWN - Lancer en root (sudo) : descripteurs des processus QEMU illisibles"; exit $UNKNOWN; }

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

fichier_etat="/var/tmp/check_qemu_processus_$(tr -c 'a-zA-Z0-9' '_' <<< "$uri").etat"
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
pire_surplus=0; pire_surplus_nom=""; pire_fd=0; total_threads=0; perf=""
for dom in "${domaines[@]}"; do
    pid=$(pid_qemu "$dom")
    [[ -z "$pid" || ! -r "/proc/${pid}/status" ]] && continue
    vs_doux xml dumpxml "$dom" || { illisible "$dom" "$xml"; continue; }
    unite=$(attribut_xml "$xml" memory unit)
    ram_kio=$(en_kio "$(texte_xml "$xml" memory)" "${unite:-KiB}")
    rss=$(awk '/^VmRSS:/ { print $2 }' "/proc/${pid}/status")
    hp=$(awk '/^HugetlbPages:/ { print $2 }' "/proc/${pid}/status")
    threads=$(awk '/^Threads:/ { print $2 }' "/proc/${pid}/status")
    total_threads=$(( total_threads + ${threads:-0} ))
    surplus=$(( (${rss:-0} + ${hp:-0} - ram_kio) / 1024 ))
    (( surplus < 0 )) && surplus=0
    (( surplus > pire_surplus )) && { pire_surplus=$surplus; pire_surplus_nom=$dom; }
    if (( surplus >= surplus_critical )); then
        signaler $CRITICAL "${dom} : QEMU consomme ${surplus} Mio de plus que la RAM de l'invité (fuite probable)"
    elif (( surplus >= surplus_warning )); then
        signaler $WARNING "${dom} : QEMU consomme ${surplus} Mio de plus que la RAM de l'invité"
    fi

    nb_fd=$(find "/proc/${pid}/fd" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)
    limite=$(awk '/^Max open files/ { print $4 }' "/proc/${pid}/limits" 2>/dev/null)
    if [[ "$limite" =~ ^[0-9]+$ ]] && (( limite > 0 )); then
        pct=$(( nb_fd * 100 / limite ))
        (( pct > pire_fd )) && pire_fd=$pct
        if (( pct >= fd_critical )); then
            signaler $CRITICAL "${dom} : ${nb_fd}/${limite} descripteurs ouverts (${pct} %)"
        elif (( pct >= fd_warning )); then
            signaler $WARNING "${dom} : ${nb_fd}/${limite} descripteurs ouverts (${pct} %)"
        fi
    fi

    # Threads en D : état après la dernière parenthèse (les noms des
    # threads vCPU contiennent des espaces)
    bloques=""
    for st in /proc/"${pid}"/task/*/stat; do
        ligne=$(< "$st") 2>/dev/null || continue
        reste=${ligne##*) }
        if [[ "${reste%% *}" == "D" ]]; then
            nom=${ligne#*(}; nom=${nom%)*}
            bloques+="${nom}, "
        fi
    done
    bloques=${bloques%, }
    cle="bloque:${dom}:${pid}"
    if [[ -n "$bloques" ]]; then
        nouveau[$cle]=1
        [[ -n "${ancien[$cle]:-}" ]] && signaler $CRITICAL "${dom} : thread(s) ${bloques} bloqué(s) en attente d'E/S depuis le contrôle précédent (stockage figé ?)"
    fi
    perf+=" '$(tr -c 'a-zA-Z0-9_.-' '_' <<< "$dom" | sed 's/_$//')_surplus'=${surplus}MB;${surplus_warning};${surplus_critical};0"
done
ecrire_etat

prefixe="Processus QEMU ${uri}"
perfdata="'surplus_max'=${pire_surplus}MB;${surplus_warning};${surplus_critical};0 'descripteurs_max'=${pire_fd}%;${fd_warning};${fd_critical};0;100 'threads'=${total_threads};;;0${perf}"
texte_ok="${#domaines[@]} domaine(s) actif(s), surconsommation la plus forte ${pire_surplus} Mio${pire_surplus_nom:+ (${pire_surplus_nom})}, descripteurs à ${pire_fd} % au plus, aucun thread bloqué"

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
