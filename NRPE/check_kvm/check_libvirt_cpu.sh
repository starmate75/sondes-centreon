#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_cpu.sh
# Description : Mesure, pour chaque domaine libvirt, l'occupation de ses vCPU
#               vue de l'hôte et le temps où ils attendaient un processeur
#               physique (équivalent du « steal » de l'invité), entre deux
#               contrôles
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_libvirt_cpu.sh [-U <uri>] [-d <regex>] [-x <regex>]
#               [-w <pct>] [-c <pct>] [-W <pct>] [-C <pct>] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# Un invité qui « rame » à 40 % de CPU n'a pas forcément trop de travail :
# ses vCPU peuvent passer la moitié du temps prêts à tourner, en file
# d'attente derrière ceux des autres domaines. Le noyau de l'hôte compte ce
# temps par thread vCPU (schedstat, exposé par libvirt en vcpu.N.delay) ;
# c'est la mesure fiable de la contention, quand le steal de l'invité dépend
# de son noyau et de kvm-clock.
#
# Contrôles, par domaine actif :
#   - occupation moyenne des vCPU ≥ -w / -c % (défaut 90 / 98) : domaine
#     saturé, à agrandir
#   - attente d'un processeur physique ≥ -W / -C % du temps (défaut 5 / 15),
#     pire vCPU : hôte en contention
# Premier passage : relevé seul, mesures au contrôle suivant. Libvirt
# antérieur à 9.x sans vcpu.N.delay : attente non mesurée.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Hôte de calcul, occupation élevée normale :
#   ./check_libvirt_cpu.sh -w 101 -c 101
#
#   --- Intégration NRPE ---
#   command[check_libvirt_cpu]=/usr/lib/nagios/plugins/check_libvirt_cpu.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_cpu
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
cpu_warning=90
cpu_critical=98
att_warning=5
att_critical=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -w  Occupation moyenne des vCPU d'un domaine avant WARNING, en % (défaut 90)
  -c  Occupation moyenne des vCPU d'un domaine avant CRITICAL, en % (défaut 98)
  -W  Attente d'un processeur physique (pire vCPU) avant WARNING, en % (défaut 5)
  -C  Attente d'un processeur physique (pire vCPU) avant CRITICAL, en % (défaut 15)
AIDE
}

while getopts "U:d:x:t:w:c:W:C:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        w) cpu_warning="$OPTARG" ;;
        c) cpu_critical="$OPTARG" ;;
        W) att_warning="$OPTARG" ;;
        C) att_critical="$OPTARG" ;;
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
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

fichier_etat="/var/tmp/check_libvirt_cpu_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "$uri").etat"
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
(( ${#domaines[@]} > 0 )) && lire_domstats --cpu-total --vcpu

pire_cpu=0; pire_cpu_nom=""; pire_att=0; pire_att_nom=""; mesures=0
perf_domaines=""
for dom in "${domaines[@]}"; do
    vcpus=${stats["${dom}:vcpu.current"]:-0}
    (( vcpus > 0 )) || continue
    # Le compteur de chaque domaine porte sa propre date : un domaine
    # redémarré entre deux contrôles repart de zéro (delta vide)
    delta dt "${dom}.cpu" "${stats["${dom}:cpu.time"]:-0}"
    att_max=-1
    for (( v = 0; v < vcpus; v++ )); do
        d=${stats["${dom}:vcpu.${v}.delay"]:-}
        [[ -z "$d" ]] && continue
        delta da "${dom}.delay.${v}" "$d"
        [[ -n "$da" ]] && (( ecart > 0 )) || continue
        a=$(( da / 10000000 / ecart ))
        (( a > att_max )) && att_max=$a
    done
    [[ -n "$dt" ]] && (( ecart > 0 )) || continue
    mesures=$(( mesures + 1 ))
    occ=$(( dt / 10000000 / ecart / vcpus ))
    (( occ > pire_cpu )) && { pire_cpu=$occ; pire_cpu_nom=$dom; }
    if (( occ >= cpu_critical )); then
        signaler $CRITICAL "${dom} : vCPU occupés à ${occ} % (${vcpus} vCPU)"
    elif (( occ >= cpu_warning )); then
        signaler $WARNING "${dom} : vCPU occupés à ${occ} % (${vcpus} vCPU)"
    fi
    if (( att_max >= 0 )); then
        (( att_max > pire_att )) && { pire_att=$att_max; pire_att_nom=$dom; }
        if (( att_max >= att_critical )); then
            signaler $CRITICAL "${dom} : un vCPU a attendu un processeur physique ${att_max} % du temps (contention de l'hôte)"
        elif (( att_max >= att_warning )); then
            signaler $WARNING "${dom} : un vCPU a attendu un processeur physique ${att_max} % du temps (contention de l'hôte)"
        fi
    fi
    nom_perf=$(tr -c 'a-zA-Z0-9_.-' '_' <<< "$dom"); nom_perf=${nom_perf%_}
    perf_domaines+=" '${nom_perf}_cpu'=${occ}%;${cpu_warning};${cpu_critical};0;100"
    (( att_max >= 0 )) && perf_domaines+=" '${nom_perf}_attente'=${att_max}%;${att_warning};${att_critical};0;100"
done
ecrire_etat

prefixe="CPU libvirt ${uri}"
perfdata="'pire_occupation'=${pire_cpu}%;${cpu_warning};${cpu_critical};0;100 'pire_attente'=${pire_att}%;${att_warning};${att_critical};0;100${perf_domaines}"
if (( mesures == 0 )); then
    texte_ok="${#domaines[@]} domaine(s) actif(s) relevé(s), mesures au prochain contrôle"
else
    texte_ok="${mesures} domaine(s), pire occupation ${pire_cpu} %${pire_cpu_nom:+ (${pire_cpu_nom})}, pire attente d'un processeur ${pire_att} %${pire_att_nom:+ (${pire_att_nom})}"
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
