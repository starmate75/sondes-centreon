#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_checkpoints.sh
# Description : Contrôle la chaîne de sauvegarde incrémentale des domaines
#               libvirt par checkpoints (virsh backup-begin) : fraîcheur du
#               dernier checkpoint, checkpoints accumulés, disques sortis de
#               la chaîne, bitmap absente de l'image
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_libvirt_checkpoints.sh [-U <uri>] [-d <regex>]
#               [-x <regex>] [-w <heures>] [-c <heures>] [-n <nombre>]
#               [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# Les outils de sauvegarde incrémentale de KVM (virtnbdbackup, Veeam,
# Proxmox Backup, scripts maison) posent un checkpoint à chaque passage :
# une bitmap des blocs modifiés par disque. Le checkpoint le plus récent
# donne donc la date de la dernière sauvegarde réussie, vue de l'hyperviseur,
# quel que soit l'outil. Les checkpoints que l'outil oublie de supprimer
# gardent chacun une bitmap active : chaque écriture de l'invité les met
# toutes à jour.
#
# Contrôles, par domaine possédant des checkpoints :
#   - dernier checkpoint plus vieux que -w / -c heures (défaut 26 / 50)
#   - checkpoints ≥ -n (défaut 10)                 → WARNING
#   - disque qcow2 du domaine absent du dernier checkpoint (ajouté après le
#     début de la chaîne : jamais sauvegardé en incrémental) → WARNING
#   - domaine actif : bitmap du dernier checkpoint absente du disque
#     (image restaurée ou convertie : la prochaine incrémentale sera fausse
#     ou refusée)                                  → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Sauvegarde toutes les 6 heures :
#   ./check_libvirt_checkpoints.sh -w 7 -c 13
#
#   --- Intégration NRPE ---
#   command[check_libvirt_checkpoints]=/usr/lib/nagios/plugins/check_libvirt_checkpoints.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_checkpoints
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
heures_warning=26
heures_critical=50
nombre_max=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -w  Âge du dernier checkpoint avant WARNING, en heures (défaut 26)
  -c  Âge du dernier checkpoint avant CRITICAL, en heures (défaut 50)
  -n  Nombre de checkpoints d'un domaine avant WARNING (défaut 10)
AIDE
}

while getopts "U:d:x:t:w:c:n:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        w) heures_warning="$OPTARG" ;;
        c) heures_critical="$OPTARG" ;;
        n) nombre_max="$OPTARG" ;;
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

maintenant=$(date +%s)
choisir_domaines tous
vs actifs list --name
doms=0; pire=0; pire_nom=""
for dom in "${domaines[@]}"; do
    vs_doux noms checkpoint-list "$dom" --name || continue
    [[ -z "${noms//[[:space:]]/}" ]] && continue
    doms=$(( doms + 1 ))
    nb=0; recent=0; recent_nom=""; recent_xml=""
    while IFS= read -r ck; do
        [[ -z "$ck" ]] && continue
        nb=$(( nb + 1 ))
        vs_doux xml checkpoint-dumpxml "$dom" "$ck" || continue
        cree=$(texte_xml "$xml" creationTime)
        [[ "$cree" =~ ^[0-9]+$ ]] && (( cree >= recent )) && { recent=$cree; recent_nom=$ck; recent_xml=$xml; }
    done <<< "$noms"
    age=$(( (maintenant - recent) / 3600 ))
    (( age >= pire )) && { pire=$age; pire_nom="${dom}/${recent_nom}"; }
    if (( age >= heures_critical )); then
        signaler $CRITICAL "${dom} : dernier checkpoint ${recent_nom} vieux de ${age} h (sauvegarde incrémentale arrêtée ?)"
    elif (( age >= heures_warning )); then
        signaler $WARNING "${dom} : dernier checkpoint ${recent_nom} vieux de ${age} h (sauvegarde incrémentale arrêtée ?)"
    fi
    (( nb >= nombre_max )) && signaler $WARNING "${dom} : ${nb} checkpoints, autant de bitmaps mises à jour à chaque écriture"

    # Disques qcow2 du domaine face aux disques couverts par le dernier checkpoint
    vs_doux def dumpxml "$dom" || { illisible "$dom" "$def"; continue; }
    couverts=$(grep -oE "<disk name=['\"][^'\"]+['\"] checkpoint=['\"]bitmap['\"]" <<< "$recent_xml" | grep -oE "name=['\"][^'\"]+" | sed -E "s/name=['\"]//")
    while IFS= read -r cible; do
        [[ -z "$cible" ]] && continue
        grep -qxF -- "$cible" <<< "$couverts" || signaler $WARNING "${dom} : disque ${cible} hors du dernier checkpoint (jamais sauvegardé en incrémental)"
    done < <(tr -d '\n' <<< "$def" | sed 's#</disk>#</disk>\n#g' | grep -E "device=['\"]disk['\"]" | grep -E "<driver [^>]*type=['\"]qcow2['\"]" | grep -oE "<target dev=['\"][^'\"]+" | sed -E "s/<target dev=['\"]//")
    # Domaine actif : la bitmap doit exister dans les disques. checkpoint-dumpxml
    # --size la fait mesurer par QEMU (API de libvirt : qemu-monitor-command
    # marquerait le domaine « tainted »)
    if grep -qxF -- "$dom" <<< "$actifs"; then
        if ! vs_doux taille checkpoint-dumpxml "$dom" "$recent_nom" --size; then
            signaler $CRITICAL "${dom} : bitmap du checkpoint ${recent_nom} illisible ($(erreur_virsh "$taille"))"
        elif grep -qE "checkpoint=['\"]bitmap['\"]" <<< "$taille" && ! grep -qE " size=['\"][0-9]+['\"]" <<< "$taille"; then
            signaler $CRITICAL "${dom} : bitmap du checkpoint ${recent_nom} absente des disques (image restaurée ou convertie)"
        fi
    fi
done

prefixe="Checkpoints libvirt ${uri}"
perfdata="'domaines_sauvegardes'=${doms};;;0 'plus_vieux_dernier_checkpoint'=${pire}h;${heures_warning};${heures_critical};0"
if (( doms == 0 )); then
    texte_ok="aucun domaine en sauvegarde incrémentale (aucun checkpoint)"
else
    texte_ok="${doms} domaine(s) en sauvegarde incrémentale, dernier checkpoint le plus ancien : ${pire} h (${pire_nom})"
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
