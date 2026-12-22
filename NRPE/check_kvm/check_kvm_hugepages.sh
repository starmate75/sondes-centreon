#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kvm_hugepages.sh
# Description : Contrôle les pages mémoire larges (hugepages) d'un hyperviseur
#               KVM face aux domaines libvirt qui les réclament : réserve
#               insuffisante pour redémarrer un domaine, mémoire réservée
#               que personne n'utilise, pages excédentaires
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_kvm_hugepages.sh [-U <uri>] [-d <regex>] [-x <regex>]
#               [-g <gaspillage_pct>] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# Les hugepages se réservent d'avance (vm.nr_hugepages, ou au démarrage pour
# les pages de 1 Gio) et la RAM réservée disparaît pour tout le reste. Deux
# pannes classiques, toutes deux silencieuses jusqu'au jour J :
#   - la réserve est trop petite : un domaine arrêté (ou en autostart après
#     un redémarrage de l'hôte) ne pourra pas démarrer, « unable to map
#     backing store for guest RAM » ;
#   - la réserve n'est plus utilisée (domaine supprimé, configuration changée) :
#     des Gio de RAM perdus pour l'hôte et le cache de pages.
#
# Contrôles, par taille de page :
#   - pages libres non réservées < mémoire des domaines persistants arrêtés
#     configurés en hugepages : autostart → CRITICAL, sinon → WARNING
#   - réserve sans aucun domaine configuré pour elle → WARNING
#   - pages libres non réclamées > -g % de la réserve (défaut 50), au-delà
#     du besoin des domaines arrêtés → WARNING (gaspillage)
#   - pages excédentaires (surplus, overcommit_hugepages) → information
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tous les domaines de l'hôte :
#   ./check_kvm_hugepages.sh
#
#   --- Intégration NRPE ---
#   command[check_kvm_hugepages]=/usr/lib/nagios/plugins/check_kvm_hugepages.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_kvm_hugepages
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
gaspillage=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -g  Part de la réserve libre et non réclamée avant WARNING, en % (défaut 50)
AIDE
}

while getopts "U:d:x:t:g:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        g) gaspillage="$OPTARG" ;;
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

prefixe="Hugepages $(uname -n)"
taille_defaut=$(awk '/^Hugepagesize:/ { print $2 }' /proc/meminfo)

# Réserve par taille de page (Kio) : totale, libre, réservée, excédentaire
declare -A total=() libre=() reservee=() surplus=()
for d in /sys/kernel/mm/hugepages/hugepages-*kB; do
    [[ -d "$d" ]] || continue
    t=${d##*hugepages-}; t=${t%kB}
    total[$t]=$(cat "$d/nr_hugepages")
    libre[$t]=$(cat "$d/free_hugepages")
    reservee[$t]=$(cat "$d/resv_hugepages")
    surplus[$t]=$(cat "$d/surplus_hugepages")
done
(( ${#total[@]} == 0 )) && { echo "UNKNOWN - ${prefixe} : noyau sans hugepages (/sys/kernel/mm/hugepages absent)"; exit $UNKNOWN; }

# Domaines configurés en hugepages : besoin des domaines arrêtés, par taille
declare -A besoin=() besoin_autostart=() configures=() noms_arretes=()
choisir_domaines tous
vs actifs list --name
vs autostart list --all --autostart --name
for dom in "${domaines[@]}"; do
    vs_doux xml dumpxml --inactive "$dom" || { illisible "$dom" "$xml"; continue; }
    bloc=$(sed -n '/<memoryBacking>/,/<\/memoryBacking>/p' <<< "$xml")
    grep -q '<hugepages' <<< "$bloc" || continue
    taille=$(attribut_xml "$bloc" page size)
    unite=$(attribut_xml "$bloc" page unit)
    [[ -n "$taille" ]] && taille=$(en_kio "$taille" "${unite:-KiB}") || taille=$taille_defaut
    configures[$taille]=$(( ${configures[$taille]:-0} + 1 ))
    grep -qxF -- "$dom" <<< "$actifs" && continue
    memoire=$(texte_xml "$xml" memory)
    unite_mem=$(attribut_xml "$xml" memory unit)
    kio=$(en_kio "$memoire" "${unite_mem:-KiB}")
    pages=$(( (kio + taille - 1) / taille ))
    besoin[$taille]=$(( ${besoin[$taille]:-0} + pages ))
    noms_arretes[$taille]+="${dom} "
    grep -qxF -- "$dom" <<< "$autostart" && besoin_autostart[$taille]=$(( ${besoin_autostart[$taille]:-0} + pages ))
done

# Taille lisible d'un nombre de pages
taille_pages() {
    local kio=$(( $1 * $2 ))
    if (( kio >= 1048576 )); then
        LC_ALL=C awk -v k="$kio" 'BEGIN { printf "%.1f Gio", k / 1048576 }'
    else
        echo "$((kio / 1024)) Mio"
    fi
}

perfdata=""
resume=()
for t in $(printf '%s\n' "${!total[@]}" | sort -n); do
    nom_taille=$( (( t >= 1048576 )) && echo "$((t / 1048576))G" || echo "$((t / 1024))M" )
    disponibles=$(( libre[$t] - reservee[$t] ))
    utilisees=$(( total[$t] - libre[$t] + reservee[$t] ))
    perfdata+="'pages_${nom_taille}_utilisees'=${utilisees};;;0;${total[$t]} 'pages_${nom_taille}_libres'=${disponibles};;;0;${total[$t]} "
    (( total[$t] == 0 && ${configures[$t]:-0} == 0 )) && continue
    resume+=("${nom_taille} : ${utilisees}/${total[$t]} utilisées")
    b=${besoin[$t]:-0}
    if (( b > disponibles )); then
        liste=${noms_arretes[$t]% }
        if (( ${besoin_autostart[$t]:-0} > disponibles )); then
            signaler $CRITICAL "pages ${nom_taille} : $(taille_pages "$disponibles" "$t") libres pour $(taille_pages "$b" "$t") demandées par les domaines arrêtés (${liste// /, }), en autostart : ils ne démarreront pas avec l'hôte"
        else
            signaler $WARNING "pages ${nom_taille} : $(taille_pages "$disponibles" "$t") libres pour $(taille_pages "$b" "$t") demandées par les domaines arrêtés (${liste// /, })"
        fi
    fi
    if (( total[$t] > 0 && ${configures[$t]:-0} == 0 )); then
        signaler $WARNING "pages ${nom_taille} : $(taille_pages "${total[$t]}" "$t") réservées sans aucun domaine configuré pour elles (RAM perdue pour l'hôte)"
    elif (( total[$t] > 0 )); then
        oisives=$(( disponibles - b ))
        (( oisives > 0 && oisives * 100 >= total[$t] * gaspillage )) && signaler $WARNING "pages ${nom_taille} : $(taille_pages "$oisives" "$t") réservées que ni les domaines actifs ni les arrêtés ne réclament ($((oisives * 100 / total[$t])) % de la réserve)"
    fi
    (( surplus[$t] > 0 )) && resume+=("${surplus[$t]} page(s) ${nom_taille} excédentaire(s)")
done
perfdata=${perfdata% }

if (( ${#resume[@]} == 0 )); then
    texte_ok="aucune réserve de hugepages ni domaine qui en réclame"
else
    texte_ok=$(printf '%s / ' "${resume[@]}"); texte_ok=${texte_ok% / }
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
