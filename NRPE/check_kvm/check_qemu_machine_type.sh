#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_qemu_machine_type.sh
# Description : Repère les domaines libvirt dont le type de machine
#               (pc-q35-5.2, pc-i440fx-2.11…) est déclaré obsolète par le
#               QEMU installé, ou n'existe plus du tout : le domaine ne
#               redémarrera pas après la prochaine mise à jour de QEMU, ou
#               plus jamais
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_qemu_machine_type.sh [-U <uri>] [-d <regex>]
#               [-x <regex>] [-v <versions>] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# Le type de machine fige le matériel virtuel présenté à l'invité ; libvirt
# l'écrit en version complète à la création du domaine (q35 devient
# pc-q35-10.2) pour que l'invité ne voie jamais son matériel changer. QEMU
# garde ces versions quelques années, les marque obsolètes, puis les retire.
# Un domaine créé il y a six ans et jamais arrêté depuis tourne très bien…
# jusqu'à son premier redémarrage à froid après la mise à jour qui a retiré
# son type : « unsupported machine type ». Les migrations vers un hôte plus
# récent échouent de la même façon.
#
# Contrôles, sur la définition persistante de chaque domaine :
#   - type de machine absent du QEMU installé : CRITICAL si le domaine est
#     arrêté (il ne démarre plus), WARNING s'il tourne encore (il ne
#     redémarrera pas)
#   - type de machine marqué obsolète (deprecated) par QEMU → WARNING
#   - -v N : type versionné en retard de N versions majeures ou plus sur
#     le type canonique courant → WARNING (défaut 0 : non contrôlé)
# Changer de type de machine modifie le matériel vu par l'invité : à faire
# arrêté, pendant une fenêtre de maintenance (Windows peut redemander son
# activation).
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Signaler aussi les types en retard de cinq versions majeures :
#   ./check_qemu_machine_type.sh -v 5
#
#   --- Intégration NRPE ---
#   command[check_qemu_machine_type]=/usr/lib/nagios/plugins/check_qemu_machine_type.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_qemu_machine_type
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
retard_max=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -v  Retard en versions majeures sur le type canonique avant WARNING (défaut 0 : non contrôlé)
AIDE
}

while getopts "U:d:x:t:v:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        v) retard_max="$OPTARG" ;;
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

# Types de machine connus, par architecture : « arch type obsolète(0|1) »,
# et types canoniques « arch famille version_majeure »
vs capacites capabilities
connus=$(tr -d '\n' <<< "$capacites" | sed 's#<guest>#\n<guest>#g' | grep '^<guest>' | while IFS= read -r invite; do
    arch=$(grep -oE "<arch name=['\"][^'\"]+" <<< "$invite" | head -1 | sed -E "s/.*['\"]//")
    grep -oE "<machine[^>]*>[^<]+</machine>" <<< "$invite" | sed -E "s#^<machine([^>]*)>([^<]+)</machine>#\2 \1#" | while read -r nom attributs; do
        obs=0; [[ "$attributs" == *"deprecated='yes'"* || "$attributs" == *'deprecated="yes"'* ]] && obs=1
        canon=$(grep -oE "canonical=['\"][^'\"]+" <<< "$attributs" | sed -E "s/.*['\"]//")
        echo "${arch} ${nom} ${obs} ${canon}"
    done
done | sort -u)
[[ -z "$connus" ]] && { echo "UNKNOWN - Aucun type de machine dans les capacités de ${uri}"; exit $UNKNOWN; }

# Version majeure courante d'une famille (pc-q35, pc-i440fx…) pour une
# architecture : celle du type canonique numérique le plus récent
majeure_courante() {
    awk -v a="$1" -v f="$2" '$1 == a { n = $2; if ($4 != "") n = $4 ; if (n ~ "^" f "-[0-9]+\\.[0-9]+$") { sub("^" f "-", "", n); split(n, v, "."); if (v[1] + 0 > m) m = v[1] + 0 } } END { print m + 0 }' <<< "$connus"
}

choisir_domaines tous
vs actifs list --name
nb_obsoletes=0; nb_absents=0; retard_pire=0
for dom in "${domaines[@]}"; do
    vs_doux xml dumpxml --inactive "$dom" || { illisible "$dom" "$xml"; continue; }
    arch=$(attribut_xml "$xml" type arch)
    machine=$(attribut_xml "$xml" type machine)
    [[ -z "$machine" ]] && continue
    ligne=$(awk -v a="$arch" -v m="$machine" '$1 == a && $2 == m { print; exit }' <<< "$connus")
    if [[ -z "$ligne" ]]; then
        nb_absents=$(( nb_absents + 1 ))
        if grep -qxF -- "$dom" <<< "$actifs"; then
            signaler $WARNING "${dom} : type de machine ${machine} retiré du QEMU installé, le domaine ne redémarrera pas après son arrêt"
        else
            signaler $CRITICAL "${dom} : type de machine ${machine} retiré du QEMU installé, le domaine ne démarre plus"
        fi
        continue
    fi
    if [[ "$(awk '{ print $3 }' <<< "$ligne")" == "1" ]]; then
        nb_obsoletes=$(( nb_obsoletes + 1 ))
        signaler $WARNING "${dom} : type de machine ${machine} déclaré obsolète par QEMU, à changer avant la mise à jour qui le retirera"
    fi
    if [[ "$machine" =~ ^(.+)-([0-9]+)\.[0-9]+$ ]]; then
        famille=${BASH_REMATCH[1]}; majeure=${BASH_REMATCH[2]}
        courante=$(majeure_courante "$arch" "$famille")
        retard=$(( courante > majeure ? courante - majeure : 0 ))
        (( retard > retard_pire )) && retard_pire=$retard
        (( retard_max > 0 && retard >= retard_max )) && signaler $WARNING "${dom} : type de machine ${machine} en retard de ${retard} versions majeures sur ${famille}-${courante}.x"
    fi
done

prefixe="Types de machine QEMU ${uri}"
perfdata="'obsoletes'=${nb_obsoletes};;;0 'retires'=${nb_absents};;;0 'retard_max_versions'=${retard_pire};;;0"
texte_ok="${#domaines[@]} domaine(s), aucun type de machine obsolète ni retiré"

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
