#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_reseaux.sh
# Description : Contrôle les réseaux virtuels libvirt : réseau inactif
#               utilisé par un domaine, pont absent, dnsmasq (DHCP/DNS) mort,
#               plage DHCP épuisée, règles de NAT disparues du pare-feu et
#               routage IPv4 coupé
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_libvirt_reseaux.sh [-U <uri>] [-n <regex>]
#               [-w <pct>] [-c <pct>] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur. Le contrôle des règles de NAT
# lit le pare-feu : root (sudo) ; sans root, il est sauté.
#
# Un « systemctl restart firewalld », un « nft flush ruleset » ou un script
# de pare-feu maison efface les règles que libvirt avait posées : le réseau
# reste « actif », les invités gardent leur adresse, et plus rien ne sort.
# De même, dnsmasq tué ne se voit qu'au renouvellement des baux.
#
# Contrôles, par réseau :
#   - réseau inactif utilisé par un domaine actif ou en autostart, ou
#     lui-même en autostart                          → CRITICAL
#   - pont du réseau absent de l'hôte               → CRITICAL
#   - réseau avec DHCP ou DNS dont le dnsmasq ne tourne plus → CRITICAL
#   - baux DHCP ≥ -w / -c % de la plage (défaut 80 / 95)
#   - mode nat : aucune règle de masquerade pour le sous-réseau → CRITICAL
#   - mode nat ou route avec net.ipv4.ip_forward = 0  → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tous les réseaux, avec le contrôle du pare-feu :
#   sudo ./check_libvirt_reseaux.sh
#
#   --- Intégration NRPE ---
#   command[check_libvirt_reseaux]=sudo /usr/lib/nagios/plugins/check_libvirt_reseaux.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_reseaux
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

uri="qemu:///system"
filtre=""
delai=20
baux_warning=80
baux_critical=95

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -n  Expression régulière des réseaux à contrôler (défaut : tous)
  -w  Baux DHCP avant WARNING, en % de la plage (défaut 80)
  -c  Baux DHCP avant CRITICAL, en % de la plage (défaut 95)
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
AIDE
}

while getopts "U:n:w:c:t:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        n) filtre="$OPTARG" ;;
        w) baux_warning="$OPTARG" ;;
        c) baux_critical="$OPTARG" ;;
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

# Adresse IPv4 en entier
ip_entier() { local IFS=.; set -- $1; echo $(( ($1 << 24) + ($2 << 16) + ($3 << 8) + $4 )); }
# Longueur de préfixe d'un masque 255.255.255.0
prefixe_masque() { local IFS=. n=0 o; for o in $1; do while (( o > 0 )); do n=$(( n + (o & 1) )); o=$(( o >> 1 )); done; done; echo $n; }

# Réseaux utilisés par les domaines actifs ou en autostart
vs actifs list --name
vs auto_doms list --all --autostart --name
declare -A utilise_par=()
while IFS= read -r dom; do
    [[ -z "$dom" ]] && continue
    vs_doux x dumpxml --inactive "$dom" || { illisible "$dom" "$x"; continue; }
    while IFS= read -r r; do
        [[ -n "$r" && " ${utilise_par[$r]:-} " != *" ${dom} "* ]] && utilise_par[$r]+="${dom} "
    done < <(tr -d '\n' <<< "$x" | sed 's#</interface>#</interface>\n#g' | grep -E "<interface type=['\"]network['\"]" | grep -oE "<source network=['\"][^'\"]+" | sed -E "s/<source network=['\"]//")
done < <(printf '%s\n%s\n' "$actifs" "$auto_doms" | sort -u)

# Règles du pare-feu (root) : nftables, sinon iptables
regles=""
if (( EUID == 0 )); then
    regles=$(nft list ruleset 2>/dev/null)
    [[ -z "$regles" ]] && regles=$(iptables-save 2>/dev/null)
fi
routage=$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)

vs reseaux net-list --all --name
vs auto_reseaux net-list --all --autostart --name
nb=0; nb_actifs=0; pire=0; perf=""
while IFS= read -r net; do
    [[ -z "$net" ]] && continue
    [[ -n "$filtre" && ! "$net" =~ $filtre ]] && continue
    nb=$(( nb + 1 ))
    vs_doux info net-info "$net" || continue
    if ! grep -qE '^Active: +yes' <<< "$info"; then
        doms=${utilise_par[$net]:-}
        if [[ -n "$doms" ]]; then
            doms=${doms% }
            signaler $CRITICAL "réseau ${net} inactif, utilisé par ${doms// /, }"
        elif grep -qxF -- "$net" <<< "$auto_reseaux"; then
            signaler $CRITICAL "réseau ${net} inactif alors qu'il est en autostart"
        fi
        continue
    fi
    nb_actifs=$(( nb_actifs + 1 ))
    pont=$(awk -F': +' '/^Bridge:/ { print $2 }' <<< "$info")
    if [[ -n "$pont" && ! -e "/sys/class/net/${pont}" ]]; then
        signaler $CRITICAL "réseau ${net} : pont ${pont} absent de l'hôte"
    fi
    vs_doux xml net-dumpxml "$net" || continue
    mode=$(grep -oE "<forward mode=['\"][a-z-]+" <<< "$xml" | grep -oE '[a-z-]+$')
    [[ -z "$mode" ]] && grep -q '<forward' <<< "$xml" && mode="nat"
    adresse=$(attribut_xml "$xml" ip address)
    masque=$(attribut_xml "$xml" ip netmask)
    longueur=$(attribut_xml "$xml" ip prefix)
    [[ -z "$longueur" && -n "$masque" ]] && longueur=$(prefixe_masque "$masque")

    # dnsmasq : lancé par libvirt avec le fichier de configuration du réseau
    if grep -qE '<dhcp>|<dns' <<< "$xml" || [[ -n "$adresse" && "$mode" =~ ^(nat|route|open)?$ ]]; then
        if [[ -n "$adresse" ]] && ! grep -qE "<dns enable=['\"]no" <<< "$xml"; then
            pgrep -f "dnsmasq --conf-file=/var/lib/libvirt/dnsmasq/${net}.conf" >/dev/null || signaler $CRITICAL "réseau ${net} : dnsmasq arrêté (plus de DHCP ni de DNS pour les invités)"
        fi
    fi

    # Baux DHCP face à la taille de la plage
    debut=$(attribut_xml "$xml" range start)
    fin=$(attribut_xml "$xml" range end)
    if [[ "$debut" =~ ^[0-9.]+$ && "$fin" =~ ^[0-9.]+$ ]]; then
        taille=$(( $(ip_entier "$fin") - $(ip_entier "$debut") + 1 ))
        vs_doux baux net-dhcp-leases "$net" || baux=""
        n_baux=$(grep -cE 'ipv4 +[0-9.]+/' <<< "$baux")
        pct=$(( n_baux * 100 / taille ))
        (( pct > pire )) && pire=$pct
        if (( pct >= baux_critical )); then
            signaler $CRITICAL "réseau ${net} : ${n_baux}/${taille} baux DHCP attribués"
        elif (( pct >= baux_warning )); then
            signaler $WARNING "réseau ${net} : ${n_baux}/${taille} baux DHCP attribués"
        fi
        perf+=" '$(tr -c 'a-zA-Z0-9_.-' '_' <<< "$net" | sed 's/_$//')_baux'=${n_baux};;;0;${taille}"
    fi

    if [[ "$mode" == "nat" || "$mode" == "route" ]]; then
        [[ "$routage" == "0" ]] && signaler $CRITICAL "réseau ${net} en mode ${mode} mais net.ipv4.ip_forward = 0 (aucun paquet routé)"
    fi
    if [[ "$mode" == "nat" && -n "$regles" && -n "$adresse" && -n "$longueur" ]]; then
        reseau_ip=$(( $(ip_entier "$adresse") & (0xFFFFFFFF << (32 - longueur)) & 0xFFFFFFFF ))
        sous_reseau="$(( reseau_ip >> 24 & 255 )).$(( reseau_ip >> 16 & 255 )).$(( reseau_ip >> 8 & 255 )).$(( reseau_ip & 255 ))/${longueur}"
        grep -F -- "$sous_reseau" <<< "$regles" | grep -qiE 'masquerade|snat' || signaler $CRITICAL "réseau ${net} : plus aucune règle de NAT pour ${sous_reseau} dans le pare-feu (pare-feu rechargé sans libvirt ?), les invités ne sortent plus"
    fi
done <<< "$reseaux"

prefixe="Réseaux libvirt ${uri}"
perfdata="'reseaux_actifs'=${nb_actifs};;;0;${nb} 'pire_occupation_dhcp'=${pire}%;${baux_warning};${baux_critical};0;100${perf}"
texte_ok="${nb_actifs}/${nb} réseau(x) actif(s), ponts et dnsmasq présents, plage DHCP la plus occupée à ${pire} %"
(( EUID == 0 )) && texte_ok+=", règles de NAT en place" || texte_ok+=" (pare-feu non lu : root requis)"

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
