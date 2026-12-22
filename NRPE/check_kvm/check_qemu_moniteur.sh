#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_qemu_moniteur.sh
# Description : Mesure le temps de réponse du moniteur QEMU de chaque domaine
#               libvirt, par un appel qui le traverse (statistiques de bloc
#               et du ballon) : moniteur lent, figé, ou verrou de changement
#               d'état tenu par un travail bloqué
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_qemu_moniteur.sh [-U <uri>] [-d <regex>] [-x <regex>]
#               [-w <ms>] [-c <ms>] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# Le moniteur (QMP) est le canal par lequel libvirt pilote QEMU : arrêt,
# sauvegarde, migration, branchement à chaud, statistiques. Un QEMU dont
# la boucle principale est bloquée (E/S sur un stockage perdu, verrou
# interne) tourne encore côté invité, mais ne répond plus : plus aucune
# action d'administration n'aboutit, « virsh shutdown » ou une sauvegarde
# restent pendus, et les outils signalent « cannot acquire state change
# lock » sans dire pourquoi.
#
# La mesure passe par domstats --block --balloon, jamais par
# qemu-monitor-command, qui marquerait le domaine « tainted ». Les domaines
# sont interrogés en parallèle : un moniteur figé ne retarde pas les autres.
#
# Contrôles, par domaine actif :
#   - temps de réponse ≥ -w / -c ms (défaut 1000 / 5000)
#   - aucune réponse en -t secondes (défaut 10)          → CRITICAL
#   - verrou de changement d'état non obtenu (travail ou
#     appel précédent bloqué)                             → CRITICAL
#     libvirt ne renvoie pas d'erreur dans ce cas : après 30 s d'attente, il
#     rend des statistiques amputées de tout ce qui vient du moniteur
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Hôte chargé, seuils relâchés :
#   ./check_qemu_moniteur.sh -w 3000 -c 8000
#
#   --- Intégration NRPE ---
#   command[check_qemu_moniteur]=/usr/lib/nagios/plugins/check_qemu_moniteur.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_qemu_moniteur
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

uri="qemu:///system"
filtre=""
exclusion=""
delai=10
ms_warning=1000
ms_critical=5000

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -w  Temps de réponse avant WARNING, en ms (défaut 1000)
  -c  Temps de réponse avant CRITICAL, en ms (défaut 5000)
  -t  Délai d'attente de la réponse de chaque domaine en secondes (défaut 10)
AIDE
}

while getopts "U:d:x:t:w:c:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        w) ms_warning="$OPTARG" ;;
        c) ms_critical="$OPTARG" ;;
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

choisir_domaines actifs
travail=$(mktemp -d "${TMPDIR:-/tmp}/check_qemu_moniteur.XXXXXX") || { echo "UNKNOWN - Répertoire temporaire impossible"; exit $UNKNOWN; }
trap 'rm -rf "$travail"' EXIT

# Une mesure par domaine, en parallèle : « code_retour durée_ms » puis la sortie
i=0
for dom in "${domaines[@]}"; do
    i=$(( i + 1 ))
    (
        debut=$(date +%s%N)
        sortie=$(LC_ALL=C.UTF-8 timeout -k 2 "$delai" virsh -q -c "$uri" domstats --block --balloon -- "$dom" 2>&1)
        rc=$?
        printf '%s %s\n%s\n' "$rc" "$(( ($(date +%s%N) - debut) / 1000000 ))" "$sortie" > "${travail}/${i}"
    ) &
done
wait

pire=0; pire_nom=""; total=0; nb=0; perf=""
i=0
for dom in "${domaines[@]}"; do
    i=$(( i + 1 ))
    [[ -s "${travail}/${i}" ]] || continue
    read -r rc ms < "${travail}/${i}"
    sortie=$(tail -n +2 "${travail}/${i}")
    if (( rc == 124 || rc == 137 )); then
        signaler $CRITICAL "${dom} : moniteur QEMU sans réponse en ${delai} s (boucle principale bloquée ?)"
        ms=$(( delai * 1000 ))
    elif (( rc != 0 )); then
        if grep -qi 'state change lock' <<< "$sortie"; then
            detenteur=$(grep -oE 'held by [^)]*' <<< "$sortie" | head -1 | sed 's/^held by //')
            signaler $CRITICAL "${dom} : verrou de changement d'état indisponible${detenteur:+, tenu par ${detenteur}} (appel ou travail précédent bloqué)"
        elif grep -qiE 'domain is not running|not found' <<< "$sortie"; then
            continue
        else
            signaler $WARNING "${dom} : $(erreur_virsh "$sortie")"
        fi
    elif grep -qE 'block\.count=[1-9]' <<< "$sortie" && ! grep -q '\.rd\.reqs=' <<< "$sortie"; then
        # libvirt n'obtient pas le verrou en 30 s : il rend sans erreur les
        # seules valeurs tirées du XML, rien de ce que fournit le moniteur
        signaler $CRITICAL "${dom} : verrou de changement d'état non obtenu en ${ms} ms, statistiques incomplètes (action précédente pendue sur le moniteur)"
    elif (( ms >= ms_critical )); then
        signaler $CRITICAL "${dom} : moniteur QEMU répond en ${ms} ms"
    elif (( ms >= ms_warning )); then
        signaler $WARNING "${dom} : moniteur QEMU répond en ${ms} ms"
    fi
    nb=$(( nb + 1 )); total=$(( total + ms ))
    (( ms > pire )) && { pire=$ms; pire_nom=$dom; }
    perf+=" '$(tr -c 'a-zA-Z0-9_.-' '_' <<< "$dom" | sed 's/_$//')'=${ms}ms;${ms_warning};${ms_critical};0"
done

prefixe="Moniteurs QEMU ${uri}"
perfdata="'reponse_max'=${pire}ms;${ms_warning};${ms_critical};0${perf}"
moyenne=$(( nb > 0 ? total / nb : 0 ))
texte_ok="${nb} moniteur(s) réactif(s), ${moyenne} ms en moyenne, ${pire} ms au plus${pire_nom:+ (${pire_nom})}"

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
