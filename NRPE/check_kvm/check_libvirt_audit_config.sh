#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_audit_config.sh
# Description : Audite la définition des domaines libvirt : réglages qui
#               mettent les données en danger (cache unsafe), exposent la
#               console (VNC/SPICE sans mot de passe sur le réseau),
#               dégradent les performances (disques et cartes émulés, CPU
#               générique) ou rendent l'invité aveugle à la supervision
#               (ni agent invité, ni statistiques du ballon)
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_libvirt_audit_config.sh [-U <uri>] [-d <regex>]
#               [-x <regex>] [-i <contrôles>] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt
# (accès complet : le mot de passe des consoles n'est lu qu'avec
# --security-info, refusé aux connexions en lecture seule).
#
# Un domaine importé d'un autre hyperviseur ou créé à la main avec les
# valeurs par défaut garde un disque IDE, une carte e1000, un CPU qemu64 :
# il marche, trois à dix fois plus lentement. Un cache « unsafe » laissé
# après une installation ignore les vidages de l'invité : une coupure de
# l'hôte corrompt ses systèmes de fichiers.
#
# Contrôles (code entre crochets, pour -i), sur la définition persistante :
#   CRITICAL
#   - [cache]   disque en cache unsafe
#   - [console] VNC ou SPICE à l'écoute hors boucle locale sans mot de passe
#   WARNING
#   - [bus]     disque sur bus ide, sata ou scsi émulé hors virtio-scsi
#   - [nic]     interface émulée (e1000, e1000e, rtl8139, ne2k_pci, pcnet)
#   - [cpu]     modèle CPU générique (qemu64, kvm64…) ou absent
#   - [agent]   aucun canal d'agent invité (org.qemu.guest_agent.0)
#   - [ballon]  ballon sans période de statistiques (mémoire de l'invité
#               invisible, cf. check_libvirt_memoire)
# Les lecteurs CD et disquettes sont ignorés.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tous les domaines, sans exiger l'agent invité :
#   ./check_libvirt_audit_config.sh -i agent
#
#   --- Intégration NRPE ---
#   command[check_libvirt_audit_config]=/usr/lib/nagios/plugins/check_libvirt_audit_config.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_audit_config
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
ignores=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -i  Contrôles à ignorer, séparés par des virgules : cache, console, bus,
      nic, cpu, agent, ballon
AIDE
}

while getopts "U:d:x:t:i:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        i) ignores=",${OPTARG// /},"; ;;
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

# Vrai si le contrôle $1 n'est pas ignoré
actif() { [[ "$ignores" != *",$1,"* ]]; }

# Éléments <balise>…</balise> (ou auto-fermés) d'un XML, un par ligne
elements() {
    tr -d '\n' <<< "$1" | sed -E "s#<${2}( |>)#\n<${2}\1#g; s#</${2}>#</${2}>\n#g" | grep "^<${2}[ >]"
}

choisir_domaines tous
nb_constats=0; nb_domaines_constat=0
declare -A par_code=()
for dom in "${domaines[@]}"; do
    vs_doux xml dumpxml --inactive --security-info "$dom" || { illisible "$dom" "$xml"; continue; }
    constats=()
    critique=0

    while IFS= read -r disque; do
        [[ -z "$disque" ]] && continue
        [[ "$disque" =~ device=[\'\"](cdrom|floppy)[\'\"] ]] && continue
        cible=$(attribut_xml "$disque" target dev)
        bus=$(attribut_xml "$disque" target bus)
        cache=$(attribut_xml "$disque" driver cache)
        if actif cache && [[ "$cache" == "unsafe" ]]; then
            constats+=("${cible} en cache unsafe"); critique=1; par_code[cache]=1
        fi
        if actif bus && [[ "$bus" =~ ^(ide|sata|scsi|usb)$ ]]; then
            if [[ "$bus" == "scsi" ]] && grep -qE "<controller type=['\"]scsi['\"][^>]*model=['\"]virtio-scsi" <<< "$xml"; then
                :
            else
                constats+=("${cible} sur bus ${bus} émulé"); par_code[bus]=1
            fi
        fi
    done < <(elements "$xml" disk)

    if actif nic; then
        while IFS= read -r carte; do
            [[ -z "$carte" ]] && continue
            modele=$(attribut_xml "$carte" model type)
            mac=$(attribut_xml "$carte" mac address)
            [[ "$modele" =~ ^(e1000|e1000e|rtl8139|ne2k_pci|pcnet|i82559er)$ ]] && { constats+=("interface ${mac} émulée ${modele}"); par_code[nic]=1; }
        done < <(elements "$xml" interface | grep -vE "type=['\"]hostdev['\"]")
    fi

    if actif cpu; then
        mode=$(attribut_xml "$xml" cpu mode)
        modele=$(texte_xml "$xml" model)
        if [[ "$mode" != "host-passthrough" && "$mode" != "host-model" && "$mode" != "maximum" ]]; then
            [[ -z "$modele" || "$modele" =~ ^(qemu64|qemu32|kvm64|kvm32|pentium|486)$ ]] && { constats+=("CPU générique ${modele:-qemu64}"); par_code[cpu]=1; }
        fi
    fi

    if actif agent && ! grep -qE "name=['\"]org\.qemu\.guest_agent\.0['\"]" <<< "$xml"; then
        constats+=("sans canal d'agent invité"); par_code[agent]=1
    fi

    if actif ballon; then
        ballon=$(elements "$xml" memballoon | head -1)
        if [[ -n "$ballon" && "$(attribut_xml "$ballon" memballoon model)" != "none" ]] && ! grep -qE "<stats period=['\"][1-9]" <<< "$ballon"; then
            constats+=("ballon sans période de statistiques"); par_code[ballon]=1
        fi
    fi

    if actif console; then
        while IFS= read -r g; do
            [[ -z "$g" ]] && continue
            type=$(attribut_xml "$g" graphics type)
            [[ "$type" == "vnc" || "$type" == "spice" ]] || continue
            ecoute=$(attribut_xml "$g" graphics listen)
            [[ -z "$ecoute" ]] && ecoute=$(attribut_xml "$g" listen address)
            type_ecoute=$(attribut_xml "$g" listen type)
            [[ "$type_ecoute" == "socket" || "$type_ecoute" == "none" ]] && continue
            # Sans adresse, QEMU écoute selon vnc_listen de qemu.conf : 127.0.0.1 par défaut
            [[ -z "$ecoute" || "$ecoute" =~ ^(127\.|::1$|localhost$) ]] && continue
            mdp=$(attribut_xml "$g" graphics passwd)
            if [[ -z "$mdp" ]]; then
                constats+=("console ${type^^} ouverte sur ${ecoute} sans mot de passe"); critique=1; par_code[console]=1
            fi
        done < <(elements "$xml" graphics)
    fi

    if (( ${#constats[@]} > 0 )); then
        nb_domaines_constat=$(( nb_domaines_constat + 1 ))
        nb_constats=$(( nb_constats + ${#constats[@]} ))
        liste=$(printf '%s, ' "${constats[@]}")
        signaler $(( critique ? CRITICAL : WARNING )) "${dom} : ${liste%, }"
    fi
done

prefixe="Configuration des domaines libvirt ${uri}"
perfdata="'domaines'=${#domaines[@]};;;0 'domaines_a_corriger'=${nb_domaines_constat};;;0 'constats'=${nb_constats};;;0"
texte_ok="${#domaines[@]} domaine(s) audité(s), aucun réglage à corriger"
[[ -n "$ignores" ]] && texte_ok+=" (ignorés : $(sed 's/^,//; s/,$//; s/,/, /g' <<< "$ignores"))"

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
