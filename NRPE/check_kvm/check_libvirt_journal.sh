#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_journal.sh
# Description : Relève les erreurs apparues depuis le contrôle précédent dans
#               le journal des démons libvirt et dans le journal QEMU de
#               chaque domaine (/var/log/libvirt/qemu/<domaine>.log)
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_libvirt_journal.sh [-U <uri>] [-w <nb>] [-c <nb>] [-x <regex>]
#               [-X <regex>] [-m <minutes>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, en root (sudo) : les journaux
# QEMU des domaines ne sont lisibles que par root.
#
# Les erreurs graves d'un domaine ne remontent nulle part ailleurs : erreur
# interne KVM (« KVM internal error », vCPU arrêté), assertion ou plantage de
# QEMU, échec d'une sauvegarde ou d'une migration. Elles finissent dans le
# journal QEMU du domaine, que personne ne lit. (La panique d'un invité n'y
# laisse rien : check_libvirt_domaines la lit dans l'état du domaine.)
#
# Contrôles :
#   - erreurs nouvelles (démons : priorité err et au-delà ; QEMU : lignes
#     d'erreur du processus) ≥ -w / -c (défaut 1 / 10)
#   - message grave dans un journal QEMU (erreur interne KVM, échec
#     d'émulation, erreur d'E/S, assertion, core dump) → CRITICAL quel que
#     soit le nombre
#
# Bruit écarté par défaut (-X pour remplacer, -x pour ajouter) : client
# déconnecté brutalement (« End of file while reading data »), agent invité
# absent (sonde check_libvirt_agent), domaine arrêté pendant un appel.
# Les messages des démons suivent leur langue : motifs en anglais et français.
# Premier passage : les -m dernières minutes (défaut 15).
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   En ignorant une erreur connue de l'hôte :
#   sudo ./check_libvirt_journal.sh -x 'cgroup.*cpuset'
#
#   --- Intégration NRPE ---
#   command[check_libvirt_journal]=sudo /usr/lib/nagios/plugins/check_libvirt_journal.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_journal
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

nb_warning=1
nb_critical=10
ajout=""
bruit="End of file while reading data|Fin de fichier pendant la lecture des données|[Gg]uest agent is not (responding|connected)|agent invité QEMU n'est pas connecté|agent d'accueil ne répond pas|[Dd]omain is not running|domaine n'est pas en cours|monitor must not be NULL|moniteur ne doit pas être NULL|Unable to read from monitor: Connection reset|terminating on signal"
minutes=15
uri="qemu:///system"

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt, pour la liste des domaines (défaut qemu:///system)
  -w  Erreurs nouvelles avant WARNING (défaut 1)
  -c  Erreurs nouvelles avant CRITICAL (défaut 10)
  -x  Expression régulière d'erreurs à ignorer, en plus du bruit connu
  -X  Expression régulière du bruit connu, remplace celle par défaut
  -m  Premier passage : minutes de journal lues (défaut 15)
AIDE
}

while getopts "U:w:c:x:X:m:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        w) nb_warning="$OPTARG" ;;
        c) nb_critical="$OPTARG" ;;
        x) ajout="$OPTARG" ;;
        X) bruit="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
[[ -n "$ajout" ]] && bruit="${bruit:+${bruit}|}${ajout}"

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

prefixe="Journal libvirt $(uname -n)"
readonly GRAVE='KVM internal error|KVM: entry failed|emulation failure|[Gg]uest has panicked|guest-panicked|I/O error|[Ii]nput/output error|triple fault|Unknown savevm section|load of migration failed|Assertion .* failed|core dumped|Bad ram offset'
fichier_etat="/var/tmp/check_libvirt_journal_$(id -u).etat"
# Relevé précédent (compteurs cumulés) : « clé valeur » par ligne, la clé
# _horodatage donnant l'instant du relevé
declare -A ancien=() nouveau=()
[[ -r "$fichier_etat" ]] && while read -r cle valeur; do [[ -n "$cle" ]] && ancien[$cle]=$valeur; done < "$fichier_etat"
maintenant=$(date +%s)
ecart=0
[[ "${ancien[_horodatage]:-}" =~ ^[0-9]+$ ]] && ecart=$((maintenant - ancien[_horodatage]))

# Enregistre le relevé courant pour le contrôle suivant
ecrire_etat() {
    local cle
    nouveau[_horodatage]=$maintenant
    for cle in "${!nouveau[@]}"; do printf '%s %s\n' "$cle" "${nouveau[$cle]}"; done > "${fichier_etat}.$$" 2>/dev/null && mv -f "${fichier_etat}.$$" "$fichier_etat" 2>/dev/null
}

# Différence d'un compteur depuis le relevé précédent, rangée dans la
# variable nommée $1 (vide si inconnue, ou si le compteur est revenu en
# arrière : domaine redémarré) ; hors sous-shell pour garder « nouveau »
delta() {
    local _d_var=$1 _d_cle=$2 _d_val=$3
    nouveau[$_d_cle]=$_d_val
    printf -v "$_d_var" '%s' ""
    [[ -z "${ancien[$_d_cle]:-}" ]] && return 0
    (( _d_val >= ancien[$_d_cle] )) && printf -v "$_d_var" '%s' $((_d_val - ancien[$_d_cle]))
    return 0
}

# Démons libvirt présents sur l'hôte
timeout 10 systemctl show -p Version >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : systemd ne répond pas"; exit $UNKNOWN; }
unites=()
for u in libvirtd virtqemud virtlogd virtlockd virtnetworkd virtstoraged virtnodedevd virtsecretd virtproxyd; do
    timeout 10 systemctl cat "$u.service" >/dev/null 2>&1 && unites+=(-u "$u.service")
done

depuis=${ancien[_horodatage]:-$(( maintenant - minutes * 60 ))}
erreurs=()
if (( ${#unites[@]} == 0 )) && [[ ! -d /var/log/libvirt/qemu ]]; then
    echo "UNKNOWN - ${prefixe} : ni démon libvirt ni journaux QEMU sur cet hôte"; exit $UNKNOWN
fi
if (( ${#unites[@]} > 0 )); then
    # Sans le droit de lire le journal système, journalctl rend une liste vide et non une erreur
    [[ -n "$(timeout 10 journalctl -q -n 1 --no-pager _PID=1 2>/dev/null)" ]] || { echo "UNKNOWN - ${prefixe} : journal système illisible par $(id -un) (groupe systemd-journal requis)"; exit $UNKNOWN; }
    journal=$(LC_ALL=C timeout 20 journalctl -q --no-pager -o cat -p err --since "@${depuis}" --until "@${maintenant}" "${unites[@]}" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : lecture du journal en échec"; exit $UNKNOWN; }
    while IFS= read -r ligne; do
        [[ -z "$ligne" ]] && continue
        [[ -n "$bruit" && "$ligne" =~ $bruit ]] && continue
        erreurs+=("$ligne")
    done <<< "$journal"
fi

# Journaux QEMU : lignes ajoutées depuis la taille notée au contrôle précédent,
# pour les seuls domaines définis (une console série journalisée dans le même
# répertoire n'est pas un journal QEMU)
connus=$(LC_ALL=C.UTF-8 timeout -k 5 20 virsh -q -c "$uri" list --all --name 2>/dev/null)
graves=()
nb_qemu=0
if [[ -d /var/log/libvirt/qemu ]]; then
    [[ -r /var/log/libvirt/qemu ]] || { echo "UNKNOWN - ${prefixe} : /var/log/libvirt/qemu illisible par $(id -un) (lancer en root)"; exit $UNKNOWN; }
    for f in /var/log/libvirt/qemu/*.log; do
        [[ -f "$f" ]] || continue
        dom=$(basename "$f" .log)
        [[ -n "$connus" ]] && ! grep -qxF -- "$dom" <<< "$connus" && continue
        cle="taille:${dom}"
        taille=$(stat -c %s "$f")
        nouveau[$cle]=$taille
        avant=${ancien[$cle]:-}
        if [[ -z "$avant" ]]; then
            # Premier passage : seulement si modifié dans la fenêtre initiale
            (( $(stat -c %Y "$f") < depuis )) && continue
            avant=0
        fi
        (( taille < avant )) && avant=0
        (( taille == avant )) && continue
        while IFS= read -r ligne; do
            [[ -n "$bruit" && "$ligne" =~ $bruit ]] && continue
            if [[ "$ligne" =~ $GRAVE ]]; then
                graves+=("${dom} : $(sed -E 's/^[0-9T:.-]+Z? *//' <<< "$ligne" | cut -c1-140)")
            elif [[ "$ligne" =~ (^|[^a-z])(error|failed|Failed|erreur|échec)([^a-z]|$) ]]; then
                erreurs+=("${dom} : $(sed -E 's/^[0-9T:.-]+Z? *//' <<< "$ligne")")
                nb_qemu=$(( nb_qemu + 1 ))
            fi
        done < <(tail -c +$(( avant + 1 )) "$f" 2>/dev/null | grep -aE 'error|failed|Failed|erreur|échec|panic|fault|Assertion|core dumped|Bad ram' )
    done
fi
ecrire_etat

nb=$(( ${#erreurs[@]} + ${#graves[@]} ))
if (( ${#graves[@]} > 0 )); then
    liste=$(printf '%s\n' "${graves[@]}" | sort | uniq -c | sort -rn | head -3 | sed -E 's/^ *([0-9]+) (.*)$/\2 (×\1)/' | awk 'NR > 1 { printf " / " } { printf "%s", $0 }')
    signaler $CRITICAL "${#graves[@]} erreur(s) grave(s) de QEMU : ${liste}"
fi
if (( ${#erreurs[@]} > 0 )); then
    liste=$(printf '%s\n' "${erreurs[@]}" | sort | uniq -c | sort -rn | head -3 | sed -E 's/^ *([0-9]+) (.*)$/\2 (×\1)/' | cut -c1-160 | awk 'NR > 1 { printf " / " } { printf "%s", $0 }')
    if (( nb >= nb_critical )); then
        signaler $CRITICAL "${#erreurs[@]} erreur(s) depuis le contrôle précédent : ${liste}"
    elif (( nb >= nb_warning )); then
        signaler $WARNING "${#erreurs[@]} erreur(s) depuis le contrôle précédent : ${liste}"
    fi
fi

perfdata="'erreurs'=${nb};${nb_warning};${nb_critical};0 'erreurs_graves'=${#graves[@]};;1;0"
texte_ok="aucune erreur depuis $(date -d "@${depuis}" '+%F %H:%M') ($(( ${#unites[@]} / 2 )) démon(s), journaux QEMU lus)"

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
