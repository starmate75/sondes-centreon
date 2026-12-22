#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_pools.sh
# Description : Contrôle les pools de stockage libvirt : pool inactif,
#               remplissage, et surengagement des volumes fins (ce que les
#               disques des domaines peuvent encore réclamer face à la place
#               réellement libre), calculé par support physique
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_libvirt_pools.sh [-U <uri>] [-p <regex>] [-w <pct>]
#               [-c <pct>] [-o <pct>] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# Une image qcow2 de 500 Gio n'en occupe que ce que l'invité a écrit. La
# somme des tailles promises dépasse vite la place du stockage, sans aucun
# problème… jusqu'au jour où les invités écrivent : le premier qui ne
# trouve plus de place est mis en pause (erreur d'E/S, check_libvirt_domaines).
# Plusieurs pools posés sur le même système de fichiers partagent la même
# place libre : le surengagement se calcule donc par support, pas par pool.
#
# Contrôles :
#   - pool inactif : en autostart → CRITICAL, sinon → WARNING
#   - remplissage d'un pool ≥ -w / -c % (défaut 80 / 90)
#   - par support : tailles promises restant à écrire (capacité - allocation
#     des volumes) ≥ -o % de la place libre (défaut 100) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Surengagement toléré jusqu'à trois fois la place libre :
#   ./check_libvirt_pools.sh -o 300
#
#   --- Intégration NRPE ---
#   command[check_libvirt_pools]=/usr/lib/nagios/plugins/check_libvirt_pools.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_pools
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

uri="qemu:///system"
filtre=""
delai=20
pct_warning=80
pct_critical=90
engagement_max=100

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -p  Expression régulière des pools à contrôler (défaut : tous)
  -w  Remplissage d'un pool avant WARNING, en % (défaut 80)
  -c  Remplissage d'un pool avant CRITICAL, en % (défaut 90)
  -o  Tailles promises restant à écrire avant WARNING, en % de la place libre (défaut 100)
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
AIDE
}

while getopts "U:p:w:c:o:t:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        p) filtre="$OPTARG" ;;
        w) pct_warning="$OPTARG" ;;
        c) pct_critical="$OPTARG" ;;
        o) engagement_max="$OPTARG" ;;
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
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

# Taille « 1.50 GiB » de vol-list --details en octets
octets() { LC_ALL=C awk '{ v = $1; u = $2; m = 1
    if (u ~ /^KiB/) m = 1024; else if (u ~ /^MiB/) m = 1048576; else if (u ~ /^GiB/) m = 1073741824; else if (u ~ /^TiB/) m = 1099511627776; else if (u ~ /^PiB/) m = 1125899906842624
    printf "%.0f", v * m }' <<< "$1"; }
# Octets en texte lisible
lisible() { LC_ALL=C awk -v o="$1" 'BEGIN { split("o Kio Mio Gio Tio Pio", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf "%.1f %s", o, u[i] }'; }

vs pools pool-list --all --name
vs autostart pool-list --all --autostart --name
declare -A promis_support=() libre_support=() noms_support=() vu=()
nb=0; nb_actifs=0; pire=0; pire_nom=""; perf=""
while IFS= read -r pool; do
    [[ -z "$pool" ]] && continue
    [[ -n "$filtre" && ! "$pool" =~ $filtre ]] && continue
    nb=$(( nb + 1 ))
    vs_doux info pool-info "$pool" --bytes || { signaler $WARNING "pool ${pool} illisible ($(erreur_virsh "$info"))"; continue; }
    etat_pool=$(awk -F': +' '/^State:/ { print $2 }' <<< "$info")
    if [[ "$etat_pool" != "running" ]]; then
        case $etat_pool in
            inactive) etat_pool="inactif" ;;
            building) etat_pool="en construction" ;;
            degraded) etat_pool="dégradé" ;;
            inaccessible) etat_pool="inaccessible" ;;
        esac
        if grep -qxF -- "$pool" <<< "$autostart"; then
            signaler $CRITICAL "pool ${pool} ${etat_pool:-inactif} alors qu'il est en autostart (volumes inaccessibles)"
        else
            signaler $WARNING "pool ${pool} ${etat_pool:-inactif}"
        fi
        continue
    fi
    nb_actifs=$(( nb_actifs + 1 ))
    capacite=$(awk -F': +' '/^Capacity:/ { print $2 + 0 }' <<< "$info")
    allocation=$(awk -F': +' '/^Allocation:/ { print $2 + 0 }' <<< "$info")
    disponible=$(awk -F': +' '/^Available:/ { print $2 + 0 }' <<< "$info")
    (( capacite > 0 )) || continue
    pct=$(( allocation * 100 / capacite ))
    (( pct >= pire )) && { pire=$pct; pire_nom=$pool; }
    if (( pct >= pct_critical )); then
        signaler $CRITICAL "pool ${pool} rempli à ${pct} % ($(lisible "$disponible") libres)"
    elif (( pct >= pct_warning )); then
        signaler $WARNING "pool ${pool} rempli à ${pct} % ($(lisible "$disponible") libres)"
    fi
    perf+=" '$(tr -c 'a-zA-Z0-9_.-' '_' <<< "$pool" | sed 's/_$//')'=${pct}%;${pct_warning};${pct_critical};0;100"

    # Support physique : périphérique du répertoire cible, sinon le pool lui-même
    vs_doux xml pool-dumpxml "$pool" || continue
    chemin=$(texte_xml "$(sed -n '/<target>/,/<\/target>/p' <<< "$xml")" path)
    support=""
    [[ -n "$chemin" && -d "$chemin" ]] && support=$(stat -c %d "$chemin" 2>/dev/null)
    support=${support:-pool:${pool}}
    # Volumes fins : ce qu'il reste à écrire jusqu'à leur capacité ; un même
    # fichier vu par deux pools n'est compté qu'une fois
    vs_doux volumes vol-list "$pool" --details || continue
    while IFS= read -r ligne; do
        [[ "$ligne" =~ ^\ *(.+[^ ])\ +(/[^ ]*)\ +[a-z-]+\ +([0-9.]+\ [KMGTP]?i?B)\ +([0-9.]+\ [KMGTP]?i?B)\ *$ ]] || continue
        fichier=${BASH_REMATCH[2]}
        [[ -n "${vu[$fichier]:-}" ]] && continue
        vu[$fichier]=1
        c=$(octets "${BASH_REMATCH[3]}"); a=$(octets "${BASH_REMATCH[4]}")
        (( c > a )) && promis_support[$support]=$(( ${promis_support[$support]:-0} + c - a ))
    done <<< "$volumes"
    libre_support[$support]=$disponible
    noms_support[$support]+="${pool} "
done <<< "$pools"

for s in "${!libre_support[@]}"; do
    promis=${promis_support[$s]:-0}
    libre=${libre_support[$s]}
    (( libre > 0 )) || continue
    taux=$(( promis * 100 / libre ))
    liste=${noms_support[$s]% }
    (( taux >= engagement_max )) && signaler $WARNING "pools ${liste// /, } : $(lisible "$promis") encore promis aux volumes pour $(lisible "$libre") libres (${taux} %) : stockage en surengagement"
    perf+=" 'engagement_$(tr -c 'a-zA-Z0-9_.-' '_' <<< "${liste%% *}" | sed 's/_$//')'=${taux}%;${engagement_max};;0"
done

prefixe="Pools libvirt ${uri}"
perfdata="'pools_actifs'=${nb_actifs};;;0;${nb} 'pire_remplissage'=${pire}%;${pct_warning};${pct_critical};0;100${perf}"
texte_ok="${nb_actifs}/${nb} pool(s) actif(s), le plus rempli à ${pire} %${pire_nom:+ (${pire_nom})}, aucun surengagement"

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
