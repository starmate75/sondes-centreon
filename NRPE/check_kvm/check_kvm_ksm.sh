#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kvm_ksm.sh
# Description : Supervise la déduplication mémoire KSM d'un hyperviseur KVM :
#               état du démon, mémoire économisée, rendement, coût en
#               processeur de ksmd, et cohérence avec la surallocation de
#               mémoire des domaines
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_kvm_ksm.sh [-U <uri>] [-w <cpu_pct>] [-c <cpu_pct>]
#               [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# Un hôte dont les domaines réclament plus de mémoire qu'il n'en possède ne
# tient que par KSM (et le ballon). Qu'un ksmtuned arrêté ou un « run=0 » à la
# main coupe KSM, et la mémoire fusionnée se « défusionne » au fil des
# écritures des invités : le swap puis l'OOM killer arrivent des heures plus
# tard, sans lien apparent.
#
# Contrôles :
#   - KSM arrêté (run=0) alors que la mémoire des domaines actifs dépasse la
#     RAM de l'hôte                                → CRITICAL (sinon : relevé)
#   - défusion en cours (run=2)                    → WARNING : la mémoire
#     économisée revient d'un coup dans les invités
#   - processeur consommé par ksmd ≥ -w / -c % d'un cœur (défaut 20 / 50),
#     mesuré entre deux contrôles : pages_to_scan trop agressif
#   - bilan négatif (general_profit < 0)           → WARNING : les structures
#     de KSM coûtent plus que ce qu'il fusionne
#   - fusion entre nœuds NUMA (merge_across_nodes=1) sur un hôte multi-nœuds
#                                                  → WARNING : une page partagée
#     éloignée de la moitié des invités qui la lisent
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Hôte en surallocation mémoire :
#   ./check_kvm_ksm.sh -w 30 -c 60
#
#   --- Intégration NRPE ---
#   command[check_kvm_ksm]=/usr/lib/nagios/plugins/check_kvm_ksm.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_kvm_ksm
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
cpu_warning=20
cpu_critical=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -w  Processeur de ksmd avant WARNING, en % d'un cœur (défaut 20)
  -c  Processeur de ksmd avant CRITICAL, en % d'un cœur (défaut 50)
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
AIDE
}

while getopts "U:w:c:t:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        w) cpu_warning="$OPTARG" ;;
        c) cpu_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

readonly KSM=/sys/kernel/mm/ksm
[[ -r "${KSM}/run" ]] || { echo "UNKNOWN - KSM absent de ce noyau (${KSM})"; exit $UNKNOWN; }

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
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

prefixe="KSM $(uname -n)"
fichier_etat="/var/tmp/check_kvm_ksm_$(id -u).etat"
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

lire() { cat "${KSM}/$1" 2>/dev/null || echo 0; }
run=$(lire run)
partagees=$(lire pages_shared)
partageantes=$(lire pages_sharing)
profit=$(lire general_profit)
page=$(getconf PAGESIZE)
economie_mio=$(( partageantes * page / 1048576 ))

# Mémoire courante des domaines actifs (ballon compris) contre la RAM de l'hôte
domaines=()
choisir_domaines actifs
declare -A stats=()
memoire_domaines=0
if (( ${#domaines[@]} > 0 )); then
    lire_domstats --balloon
    for dom in "${domaines[@]}"; do
        memoire_domaines=$(( memoire_domaines + ${stats["${dom}:balloon.current"]:-0} ))
    done
fi
ram=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo)
taux=$(( memoire_domaines * 100 / ram ))

case $run in
    0)
        if (( memoire_domaines > ram )); then
            signaler $CRITICAL "KSM arrêté alors que les domaines actifs réclament ${taux} % de la RAM de l'hôte"
        fi ;;
    2)
        if (( partageantes > 0 )); then
            signaler $WARNING "défusion en cours (run=2) : ${economie_mio} Mio encore partagés vont revenir dans les invités"
        else
            signaler $WARNING "KSM laissé en défusion (run=2) : plus rien n'est fusionné, KSM est arrêté de fait"
        fi ;;
esac

# Processeur de ksmd : utime + stime (champs 14 et 15) entre deux contrôles
cpu_pct=""
pid_ksmd=$(pgrep -x ksmd | head -1)
if [[ -n "$pid_ksmd" ]]; then
    tics=$(awk '{ print $14 + $15 }' "/proc/${pid_ksmd}/stat" 2>/dev/null)
    delta tics_ecoules ksmd_tics "${tics:-0}"
    if [[ -n "$tics_ecoules" ]] && (( ecart > 0 )); then
        cpu_pct=$(( tics_ecoules * 100 / $(getconf CLK_TCK) / ecart ))
        if (( cpu_pct >= cpu_critical )); then
            signaler $CRITICAL "ksmd consomme ${cpu_pct} % d'un cœur (pages_to_scan=$(lire pages_to_scan), sleep_millisecs=$(lire sleep_millisecs))"
        elif (( cpu_pct >= cpu_warning )); then
            signaler $WARNING "ksmd consomme ${cpu_pct} % d'un cœur (pages_to_scan=$(lire pages_to_scan), sleep_millisecs=$(lire sleep_millisecs))"
        fi
    fi
fi
ecrire_etat

(( run == 1 && profit < 0 )) && signaler $WARNING "bilan négatif : KSM coûte $(( -profit / 1048576 )) Mio de plus qu'il n'économise"

noeuds=$(ls -d /sys/devices/system/node/node[0-9]* 2>/dev/null | wc -l)
(( run == 1 && noeuds > 1 )) && [[ "$(lire merge_across_nodes)" == "1" ]] && signaler $WARNING "fusion entre nœuds NUMA (merge_across_nodes=1) sur ${noeuds} nœuds : pages partagées lointaines pour une partie des invités"

case $run in
    0) libelle="arrêté" ;;
    1) libelle="actif" ;;
    2) libelle="en défusion" ;;
    *) libelle="run=${run}" ;;
esac
perfdata="'memoire_economisee'=${economie_mio}MB;;;0 'bilan'=$(( profit / 1048576 ))MB 'pages_partagees'=${partagees};;;0 'pages_partageantes'=${partageantes};;;0 'memoire_domaines'=${taux}%;;;0${cpu_pct:+ 'cpu_ksmd'=${cpu_pct}%;${cpu_warning};${cpu_critical};0}"
texte_ok="KSM ${libelle}, ${economie_mio} Mio économisés (${partagees} pages partagées par ${partageantes} références), domaines actifs à ${taux} % de la RAM"
[[ -n "$cpu_pct" ]] && texte_ok+=", ksmd ${cpu_pct} % d'un cœur"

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
