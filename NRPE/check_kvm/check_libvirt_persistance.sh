#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_persistance.sh
# Description : Repère ce qu'un redémarrage de domaine ou de l'hôte ferait
#               disparaître : domaines transitoires, et modifications faites
#               à chaud sans --config (disques, interfaces, périphériques
#               PCI, vCPU) qui ne figurent pas dans la définition persistante
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_libvirt_persistance.sh [-U <uri>] [-d <regex>]
#               [-x <regex>] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# « virsh attach-disk » sans --config, un vCPU ajouté à chaud, un domaine
# lancé par « virsh create » : tout fonctionne, jusqu'au redémarrage. Le
# disque de données ajouté en urgence il y a six mois disparaît alors de la
# machine, et l'application démarre sans lui.
#
# Contrôles, par domaine actif :
#   - domaine transitoire (sans définition persistante) → WARNING
#   - disque, interface (par adresse MAC) ou périphérique PCI présent à chaud
#     mais absent de la définition persistante          → WARNING
#   - l'inverse (ajouté avec --config seul, attend le redémarrage) → relevé
#   - nombre de vCPU actifs différent de la définition persistante → WARNING
# Changements de média des lecteurs CD et réglages du ballon : ignorés.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tous les domaines :
#   ./check_libvirt_persistance.sh
#
#   --- Intégration NRPE ---
#   command[check_libvirt_persistance]=/usr/lib/nagios/plugins/check_libvirt_persistance.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_persistance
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

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
AIDE
}

while getopts "U:d:x:t:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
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

# Disques (hors CD/disquette), MAC des interfaces et adresses PCI des
# périphériques confiés, un par ligne, triés
inventaire() {
    local xml=$1
    tr -d '\n' <<< "$xml" | sed 's#</disk>#</disk>\n#g' | grep -E "<disk [^>]*device=['\"](disk|lun)['\"]" | grep -oE "<target dev=['\"][^'\"]+" | sed -E "s/<target dev=['\"]/disque /"
    grep -oE "<mac address=['\"][^'\"]+" <<< "$xml" | sed -E "s/<mac address=['\"]/interface /"
    tr -d '\n' <<< "$xml" | sed 's#</hostdev>#</hostdev>\n#g' | grep '<hostdev ' | grep -oE "<source>.*</source>" | grep -oE "bus=['\"]0x[0-9a-f]+['\"] slot=['\"]0x[0-9a-f]+['\"] function=['\"]0x[0-9a-f]+" | tr -d "'\"" | sed 's/^/pci /'
}

choisir_domaines actifs
vs persistants list --persistent --name
nb_transitoires=0; nb_ecarts=0; nb_attente=0
for dom in "${domaines[@]}"; do
    if ! grep -qxF -- "$dom" <<< "$persistants"; then
        nb_transitoires=$(( nb_transitoires + 1 ))
        signaler $WARNING "${dom} transitoire (virsh create) : disparaît à son arrêt et au redémarrage de l'hôte"
        continue
    fi
    vs_doux vivant dumpxml "$dom" || { illisible "$dom" "$vivant"; continue; }
    vs_doux defini dumpxml --inactive "$dom" || { illisible "$dom" "$defini"; continue; }
    a_chaud=$(comm -23 <(inventaire "$vivant" | sort -u) <(inventaire "$defini" | sort -u))
    en_attente=$(comm -13 <(inventaire "$vivant" | sort -u) <(inventaire "$defini" | sort -u))
    if [[ -n "$a_chaud" ]]; then
        nb_ecarts=$(( nb_ecarts + 1 ))
        signaler $WARNING "${dom} : $(paste -sd',' <<< "$a_chaud" | sed 's/,/, /g') ajouté(s) à chaud sans --config, perdu(s) au prochain redémarrage"
    fi
    [[ -n "$en_attente" ]] && nb_attente=$(( nb_attente + 1 ))
    # vCPU : attribut current de <vcpu>, sinon sa valeur
    v_vivant=$(attribut_xml "$vivant" vcpu current); [[ -z "$v_vivant" ]] && v_vivant=$(texte_xml "$vivant" vcpu)
    v_defini=$(attribut_xml "$defini" vcpu current); [[ -z "$v_defini" ]] && v_defini=$(texte_xml "$defini" vcpu)
    if [[ -n "$v_vivant" && -n "$v_defini" && "$v_vivant" != "$v_defini" ]]; then
        nb_ecarts=$(( nb_ecarts + 1 ))
        signaler $WARNING "${dom} : ${v_vivant} vCPU actifs, ${v_defini} dans la définition persistante"
    fi
done

prefixe="Persistance libvirt ${uri}"
perfdata="'transitoires'=${nb_transitoires};;;0 'ecarts_a_chaud'=${nb_ecarts};;;0 'modifications_en_attente'=${nb_attente};;;0"
texte_ok="${#domaines[@]} domaine(s) actif(s), configuration vivante identique à la définition persistante"
(( nb_attente > 0 )) && texte_ok+=", ${nb_attente} avec des modifications en attente du prochain démarrage"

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
