#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_domaines.sh
# Description : Contrôle l'état de chaque domaine libvirt avec sa raison :
#               invité planté, domaine en pause sur erreur d'E/S ou chien de
#               garde, pause oubliée, domaine en autostart arrêté, état
#               sauvegardé (managedsave) jamais repris, domaines attendus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_libvirt_domaines.sh [-U <uri>] [-d <regex>]
#               [-x <regex>] [-n <dom1,dom2>] [-s <jours>] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# « En pause » ne veut rien dire tant qu'on ne sait pas pourquoi : une pause
# demandée par un opérateur n'a rien de commun avec la pause que QEMU impose
# quand le stockage renvoie une erreur (werror=stop) — le domaine attend, ses
# écritures en suspens, que quelqu'un libère de la place et le relance.
# L'état seul (virsh list) ne le dit pas : la raison (domstats state.reason,
# non traduite) le dit.
#
# Contrôles :
#   - planté (crashed : panique de l'invité avec on_crash=preserve) → CRITICAL
#   - en pause : erreur d'E/S, chien de garde, panique, post-copie ratée,
#     erreur d'API                                → CRITICAL
#   - en pause demandée (virsh suspend)           → WARNING (pause oubliée)
#   - en autostart mais arrêté : après plantage, échec de démarrage ou arrêt
#     du démon → CRITICAL ; arrêté proprement ou détruit → WARNING
#   - arrêté par plantage (sans autostart)        → WARNING
#   - en veille ACPI (pmsuspended)                → WARNING
#   - état sauvegardé (managedsave) de plus de -s jours (défaut 1) : le
#     prochain démarrage reprendra une mémoire figée → WARNING
#   - domaine de -n absent ou pas en marche       → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tous les domaines, deux domaines exigés en marche :
#   ./check_libvirt_domaines.sh -n web01,bdd01
#
#   --- Intégration NRPE ---
#   command[check_libvirt_domaines]=/usr/lib/nagios/plugins/check_libvirt_domaines.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_domaines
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
attendus=""
jours_sauvegarde=1

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -n  Domaines qui doivent être en marche, séparés par des virgules
  -s  Âge maximal d'un état sauvegardé (managedsave), en jours (défaut 1)
AIDE
}

while getopts "U:d:x:t:n:s:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        n) attendus="$OPTARG" ;;
        s) jours_sauvegarde="$OPTARG" ;;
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

choisir_domaines tous
vs autostart list --all --autostart --name
declare -A stats=()
(( ${#domaines[@]} > 0 )) && lire_domstats --state

# Raisons libvirt (virDomain*Reason), par état
raison_pause=(inconnue "demandée" migration sauvegarde "vidage mémoire" "erreur d'E/S" "chien de garde" "depuis un instantané" "arrêt en cours" "instantané" "panique de l'invité" "démarrage" "post-copie" "post-copie ratée" "erreur d'API")
raison_arret=(inconnue "arrêté proprement" "détruit" "planté" "migré" "sauvegardé" "échec de démarrage" "depuis un instantané" "arrêt du démon")

nb_marche=0; nb_pause=0; nb_arret=0; nb_plante=0
for dom in "${domaines[@]}"; do
    e=${stats["${dom}:state.state"]:-0}
    r=${stats["${dom}:state.reason"]:-0}
    auto=0; grep -qxF -- "$dom" <<< "$autostart" && auto=1
    case $e in
        1|2)
            nb_marche=$((nb_marche + 1))
            [[ "$r" == "11" ]] && signaler $CRITICAL "${dom} en marche après une post-copie ratée (mémoire incomplète)"
            ;;
        3)
            nb_pause=$((nb_pause + 1))
            case $r in
                5|6|10|13|14) signaler $CRITICAL "${dom} en pause : ${raison_pause[$r]}" ;;
                1) signaler $WARNING "${dom} en pause demandée (virsh suspend), jamais relancé" ;;
            esac
            ;;
        4) nb_marche=$((nb_marche + 1)) ;;
        5)
            nb_arret=$((nb_arret + 1))
            libelle=${raison_arret[$r]:-raison ${r}}
            if (( auto == 1 )); then
                case $r in
                    3|6|8) signaler $CRITICAL "${dom} en autostart mais arrêté (${libelle})" ;;
                    *) signaler $WARNING "${dom} en autostart mais arrêté (${libelle})" ;;
                esac
            elif [[ "$r" == "3" ]]; then
                signaler $WARNING "${dom} arrêté par plantage"
            fi
            # État sauvegardé : fichier de libvirt, ou à défaut dominfo
            if vs_doux info dominfo "$dom" && grep -qE '^Managed save: +yes' <<< "$info"; then
                f="/var/lib/libvirt/qemu/save/${dom}.save"
                if [[ -r "$f" ]]; then
                    age=$(( ($(date +%s) - $(stat -c %Y "$f")) / 86400 ))
                    (( age >= jours_sauvegarde )) && signaler $WARNING "${dom} : état sauvegardé (managedsave) vieux de ${age} jour(s), le démarrage reprendra cette mémoire"
                else
                    signaler $WARNING "${dom} : état sauvegardé (managedsave) en attente de reprise"
                fi
            fi
            ;;
        6)
            nb_plante=$((nb_plante + 1))
            signaler $CRITICAL "${dom} planté ($( [[ "$r" == "1" ]] && echo "panique de l'invité" || echo "raison ${r}"))"
            ;;
        7) signaler $WARNING "${dom} en veille ACPI (pmsuspended)" ;;
    esac
done

if [[ -n "$attendus" ]]; then
    IFS=',' read -r -a liste_attendus <<< "$attendus"
    for dom in "${liste_attendus[@]}"; do
        [[ -z "$dom" ]] && continue
        e=${stats["${dom}:state.state"]:-}
        if [[ -z "$e" ]]; then
            vs_doux poubelle domstate "$dom" || { signaler $CRITICAL "${dom} attendu mais inexistant"; continue; }
            signaler $CRITICAL "${dom} attendu mais hors du périmètre -d/-x"
        elif [[ "$e" != "1" && "$e" != "2" ]]; then
            grep -q "^${dom}" <<< "$(printf '%s\n' "${problemes[@]}")" || signaler $CRITICAL "${dom} attendu en marche"
        fi
    done
fi

prefixe="libvirt ${uri}"
perfdata="'en_marche'=${nb_marche};;;0 'en_pause'=${nb_pause};;;0 'arretes'=${nb_arret};;;0 'plantes'=${nb_plante};;;0"
texte_ok="${#domaines[@]} domaine(s) : ${nb_marche} en marche, ${nb_pause} en pause, ${nb_arret} arrêté(s), aucun en anomalie"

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
