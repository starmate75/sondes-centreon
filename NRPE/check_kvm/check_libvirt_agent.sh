#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_agent.sh
# Description : Contrôle l'agent invité QEMU (qemu-guest-agent) de chaque
#               domaine libvirt : canal connecté, réponse, systèmes de
#               fichiers restés gelés après une sauvegarde, dérive de
#               l'horloge de l'invité
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_libvirt_agent.sh [-U <uri>] [-d <regex>]
#               [-x <regex>] [-w <s>] [-c <s>] [-a] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# Les sauvegardes cohérentes gèlent les systèmes de fichiers de l'invité par
# l'agent (guest-fsfreeze-freeze) le temps de l'instantané. Si l'outil de
# sauvegarde meurt entre le gel et le dégel, l'invité reste gelé : toute
# écriture bloque, les services tombent un par un, et la console ne montre
# rien d'anormal. L'agent est le seul à pouvoir le dire.
#
# Contrôles, par domaine actif doté d'un canal org.qemu.guest_agent.0 :
#   - systèmes de fichiers gelés (fsfreeze « frozen ») → CRITICAL
#   - canal déconnecté (agent arrêté ou absent de l'invité) → WARNING
#   - agent connecté mais muet                     → WARNING
#   - horloge de l'invité décalée de ≥ -w / -c s (défaut 2 / 10 ; mesure à la
#     seconde) : invité sans NTP, repris après une pause ou une restauration
#   - -a : domaine sans canal d'agent              → WARNING (sinon compté)
# Rien que des API de libvirt : qemu-agent-command marquerait les domaines
# « tainted » à chaque contrôle.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Agent exigé partout (sauvegardes cohérentes) :
#   ./check_libvirt_agent.sh -a
#
#   --- Intégration NRPE ---
#   command[check_libvirt_agent]=/usr/lib/nagios/plugins/check_libvirt_agent.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_agent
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
derive_warning=2
derive_critical=10
exiger=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -w  Décalage de l'horloge de l'invité avant WARNING, en s (défaut 2)
  -c  Décalage de l'horloge de l'invité avant CRITICAL, en s (défaut 10)
  -a  Exiger un canal d'agent sur chaque domaine actif
AIDE
}

while getopts "U:d:x:t:w:c:ah" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        w) derive_warning="$OPTARG" ;;
        c) derive_critical="$OPTARG" ;;
        a) exiger=1 ;;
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

# Domaine illisible : signalé, sauf s'il vient de s'arrêter ou de disparaître
illisible() {
    grep -qiE 'domain is not running|failed to get domain|domain not found|no domain with' <<< "$2" && return
    signaler $UNKNOWN "${1} illisible ($(erreur_virsh "${2:-pas de réponse de libvirt}"))"
}

# Uniquement des API de libvirt (guestinfo, domtime) : qemu-agent-command
# marquerait chaque domaine « tainted: custom-ga-command » à chaque contrôle.
# Systèmes gelés : l'agent refuse alors toute commande hors dégel
# (« has been disabled »), le refus sur deux commandes distinctes le signe.
choisir_domaines actifs
nb_agents=0; sans_canal=0; pire=0; pire_nom=""; perf=""
for dom in "${domaines[@]}"; do
    vs_doux xml dumpxml "$dom" || { illisible "$dom" "$xml"; continue; }
    canal=$(grep -oE "<target type=['\"]virtio['\"] name=['\"]org\.qemu\.guest_agent\.0['\"][^>]*>" <<< "$xml")
    if [[ -z "$canal" ]]; then
        sans_canal=$(( sans_canal + 1 ))
        (( exiger == 1 )) && signaler $WARNING "${dom} sans canal d'agent invité"
        continue
    fi
    if [[ "$canal" == *"state='disconnected'"* || "$canal" == *'state="disconnected"'* ]]; then
        signaler $WARNING "${dom} : agent invité déconnecté (qemu-guest-agent arrêté ou absent)"
        continue
    fi
    avant=$(date +%s%N)
    if vs_doux heure domtime "$dom"; then
        apres=$(date +%s%N)
    elif [[ "$heure" == *"has been disabled"* ]] && ! vs_doux os guestinfo "$dom" --os && [[ "$os" == *"has been disabled"* ]]; then
        signaler $CRITICAL "${dom} : systèmes de fichiers GELÉS (fsfreeze), toute écriture bloque dans l'invité"
        continue
    else
        signaler $WARNING "${dom} : agent invité muet ($(erreur_virsh "$heure"))"
        continue
    fi
    nb_agents=$(( nb_agents + 1 ))
    invite=$(grep -oE '[0-9]{9,}' <<< "$heure" | head -1)
    [[ -z "$invite" ]] && continue
    # domtime est à la seconde : comparé au milieu de l'appel, arrondi à la seconde
    hote=$(( (avant + apres) / 2000000000 ))
    derive=$(( invite - hote ))
    absolue=${derive#-}
    (( absolue > pire )) && { pire=$absolue; pire_nom=$dom; }
    sens="en avance"; (( derive < 0 )) && sens="en retard"
    if (( absolue >= derive_critical )); then
        signaler $CRITICAL "${dom} : horloge de l'invité ${sens} de ${absolue} s"
    elif (( absolue >= derive_warning )); then
        signaler $WARNING "${dom} : horloge de l'invité ${sens} de ${absolue} s"
    fi
    perf+=" '$(tr -c 'a-zA-Z0-9_.-' '_' <<< "$dom" | sed 's/_$//')_derive'=${derive}s;${derive_warning};${derive_critical}"
done

prefixe="Agent invité ${uri}"
perfdata="'agents_repondant'=${nb_agents};;;0 'sans_canal'=${sans_canal};;;0 'pire_derive'=${pire}s;${derive_warning};${derive_critical};0${perf}"
texte_ok="${nb_agents} agent(s) répondant(s), aucun gel, pire dérive d'horloge ${pire} s${pire_nom:+ (${pire_nom})}"
(( sans_canal > 0 )) && texte_ok+=", ${sans_canal} domaine(s) sans canal d'agent"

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
