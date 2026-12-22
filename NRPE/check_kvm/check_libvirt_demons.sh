#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_demons.sh
# Description : Supervise les démons libvirt d'un hyperviseur, en mode
#               monolithique (libvirtd) comme modulaire (virtqemud,
#               virtnetworkd…) : démons et sockets actifs, temps de réponse,
#               file d'attente des workers, clients connectés, démon resté
#               sur un binaire remplacé par une mise à jour
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_libvirt_demons.sh [-U <uri>] [-w <ms>] [-c <ms>]
#               [-W <clients_pct>] [-C <clients_pct>] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur. File d'attente, clients et
# binaire remplacé ne se lisent qu'en root (sudo) : socket d'administration
# de libvirt et /proc/<pid>/exe ; sans root, ces contrôles sont sautés.
#
# Un démon libvirt bloqué ne fait pas tomber les domaines : ils tournent,
# mais plus rien ne se pilote (arrêt, migration, sauvegarde, sondes). Et
# virtlogd arrêté empêche tout domaine de démarrer, sans rien casser avant.
#
# Contrôles :
#   - démon de gestion QEMU (libvirtd ou virtqemud) ni actif ni activable
#     par socket                                   → CRITICAL
#   - virtlogd ni actif ni activable               → CRITICAL (démarrage des
#     domaines impossible)
#   - virtlockd absent alors que qemu.conf impose lock_manager = "lockd"
#                                                  → CRITICAL
#   - mode modulaire : virtnetworkd, virtstoraged, virtnodedevd, virtsecretd
#     ni actifs ni activables                      → WARNING
#   - temps de réponse de « virsh version » ≥ -w / -c ms (défaut 2000 / 10000),
#     pas de réponse                               → CRITICAL
#   - travaux en attente sans worker libre         → CRITICAL, en attente
#     avec workers libres                          → WARNING
#   - clients connectés ≥ -W / -C % de max_clients (défaut 80 / 95)
#   - démon exécutant un binaire supprimé (paquet mis à jour, démon pas
#     redémarré)                                   → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle complet :
#   sudo ./check_libvirt_demons.sh
#
#   --- Intégration NRPE ---
#   command[check_libvirt_demons]=sudo /usr/lib/nagios/plugins/check_libvirt_demons.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_demons
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

uri="qemu:///system"
delai=20
rep_warning=2000
rep_critical=10000
clients_warning=80
clients_critical=95

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -w  Temps de réponse avant WARNING, en ms (défaut 2000)
  -c  Temps de réponse avant CRITICAL, en ms (défaut 10000)
  -W  Clients connectés avant WARNING, en % de max_clients (défaut 80)
  -C  Clients connectés avant CRITICAL, en % de max_clients (défaut 95)
  -t  Délai maximum de chaque appel en secondes (défaut 20)
AIDE
}

while getopts "U:w:c:W:C:t:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        w) rep_warning="$OPTARG" ;;
        c) rep_critical="$OPTARG" ;;
        W) clients_warning="$OPTARG" ;;
        C) clients_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

prefixe="libvirt $(uname -n)"
command -v systemctl >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : systemd requis"; exit $UNKNOWN; }
timeout 10 systemctl show -p Version >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : systemd ne répond pas"; exit $UNKNOWN; }

# Vrai si le démon tourne ou peut être lancé à la demande par l'un de ses sockets
disponible() {
    local u
    timeout 10 systemctl is-active --quiet "$1.service" && return 0
    for u in "$1.socket" "$1-ro.socket" "$1-admin.socket"; do
        timeout 10 systemctl is-active --quiet "$u" 2>/dev/null && return 0
    done
    return 1
}

if timeout 10 systemctl is-enabled --quiet libvirtd.service 2>/dev/null || timeout 10 systemctl is-active --quiet libvirtd.service || timeout 10 systemctl is-active --quiet libvirtd.socket 2>/dev/null; then
    mode="monolithique"; demon="libvirtd"
else
    mode="modulaire"; demon="virtqemud"
fi

disponible "$demon" || signaler $CRITICAL "${demon} ni actif ni activable par socket : domaines impilotables"
disponible virtlogd || signaler $CRITICAL "virtlogd ni actif ni activable : aucun domaine ne peut démarrer"
if grep -qE '^[[:space:]]*lock_manager[[:space:]]*=[[:space:]]*"lockd"' /etc/libvirt/qemu.conf 2>/dev/null; then
    disponible virtlockd || signaler $CRITICAL "virtlockd ni actif ni activable alors que qemu.conf impose lock_manager = \"lockd\""
fi
if [[ "$mode" == "modulaire" ]]; then
    for d in virtnetworkd virtstoraged virtnodedevd virtsecretd; do
        timeout 10 systemctl cat "$d.service" >/dev/null 2>&1 || continue
        disponible "$d" || signaler $WARNING "${d} ni actif ni activable"
    done
fi

# Temps de réponse du démon, de bout en bout
debut=$(date +%s%N)
sortie=$(LC_ALL=C.UTF-8 timeout -k 5 "$delai" virsh -q -c "$uri" version 2>&1)
rc=$?
duree=$(( ($(date +%s%N) - debut) / 1000000 ))
if (( rc == 124 || rc == 137 )); then
    signaler $CRITICAL "${demon} sans réponse en ${delai} s (bloqué)"
elif (( rc != 0 )); then
    signaler $CRITICAL "connexion à ${uri} impossible ($(grep -m1 . <<< "$sortie" | sed -E 's/^error: *//' | cut -c1-120))"
elif (( duree >= rep_critical )); then
    signaler $CRITICAL "${demon} répond en ${duree} ms"
elif (( duree >= rep_warning )); then
    signaler $WARNING "${demon} répond en ${duree} ms"
fi
version=$(awk '/^Using library:/ { l = $NF } /^Running hypervisor:/ { h = $(NF-1) " " $NF } END { printf "libvirt %s / %s", l, h }' <<< "$sortie")

# Contrôles réservés à root : socket d'administration, binaire du démon
attente=""; clients=""; clients_max=""; texte_root=""
if (( EUID == 0 )); then
    if command -v virt-admin >/dev/null 2>&1; then
        pool=$(LC_ALL=C timeout -k 5 "$delai" virt-admin srv-threadpool-info "$demon" 2>/dev/null)
        attente=$(awk -F': *' '/jobQueueDepth/ { print $2 + 0 }' <<< "$pool")
        libres=$(awk -F': *' '/^freeWorkers/ { print $2 + 0 }' <<< "$pool")
        workers=$(awk -F': *' '/^nWorkers/ { print $2 + 0 }' <<< "$pool")
        if [[ -n "$attente" ]] && (( attente > 0 )); then
            if (( ${libres:-0} == 0 )); then
                signaler $CRITICAL "${attente} appel(s) en file d'attente, aucun worker libre sur ${workers} (max_workers de ${demon}.conf, ou appel bloqué sur un domaine)"
            else
                signaler $WARNING "${attente} appel(s) en file d'attente"
            fi
        fi
        cl=$(LC_ALL=C timeout -k 5 "$delai" virt-admin srv-clients-info "$demon" 2>/dev/null)
        clients=$(awk -F': *' '/^nclients /{ print $2 + 0 }' <<< "$cl")
        clients_max=$(awk -F': *' '/^nclients_max/ { print $2 + 0 }' <<< "$cl")
        if [[ -n "$clients" && "${clients_max:-0}" -gt 0 ]]; then
            pct=$(( clients * 100 / clients_max ))
            if (( pct >= clients_critical )); then
                signaler $CRITICAL "${clients}/${clients_max} clients connectés (max_clients)"
            elif (( pct >= clients_warning )); then
                signaler $WARNING "${clients}/${clients_max} clients connectés (max_clients)"
            fi
        fi
    fi
    for d in "$demon" virtlogd virtlockd virtnetworkd virtstoraged; do
        pid=$(timeout 10 systemctl show -p MainPID --value "$d.service" 2>/dev/null)
        [[ "$pid" =~ ^[1-9][0-9]*$ ]] || continue
        cible=$(readlink "/proc/${pid}/exe" 2>/dev/null)
        [[ "$cible" == *" (deleted)" ]] && signaler $WARNING "${d} tourne sur un binaire remplacé (${cible% (deleted)}) : redémarrer le démon pour appliquer la mise à jour"
    done
    texte_root=", ${attente:-?} appel(s) en attente, ${clients:-?}/${clients_max:-?} clients"
fi

perfdata="'temps_reponse'=${duree}ms;${rep_warning};${rep_critical};0${attente:+ 'file_attente'=${attente};;;0}${clients:+ 'clients'=${clients};;;0;${clients_max}}"
texte_ok="mode ${mode} (${version}), ${demon} répond en ${duree} ms, virtlogd disponible${texte_root}"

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
