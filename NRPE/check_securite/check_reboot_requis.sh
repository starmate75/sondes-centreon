#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_reboot_requis.sh
# Description : Détecte qu'un redémarrage est nécessaire après mise à jour :
#               noyau installé plus récent que le noyau courant, marqueur de la
#               distribution, bibliothèques supprimées encore utilisées, et
#               module chargé plus ancien que celui installé (pilote NVIDIA,
#               ZFS, VirtualBox… mis à jour hors noyau : aucun marqueur posé)
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_reboot_requis.sh [-m <complet|noyau|marqueur|modules|bibliotheques>]
#               [-j <jours_tolerance>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="complet"
jours_tolerance=0
libelle="Redémarrage"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        complet       réunit les trois contrôles (défaut)
        noyau         un noyau plus récent que celui en cours est installé
        marqueur      fichier /var/run/reboot-required ou needs-restarting
        modules       module chargé dont la version diffère de celle installée
        bibliotheques processus utilisant des bibliothèques supprimées
  -j  Tolérance en jours avant de passer en CRITICAL (défaut 0)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "m:j:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        j) jours_tolerance="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

raisons=""
noyau_courant=$(uname -r)
noyau_recent=""

verifier_noyau() {
    if command -v dpkg >/dev/null 2>&1; then
        # Le tri par version de dpkg évite de comparer les noyaux comme des chaînes
        noyau_recent=$(dpkg-query -W -f='${Package}\n' 'linux-image-[0-9]*' 2>/dev/null \
            | sed 's/^linux-image-//' | sort -V | tail -1)
    elif command -v rpm >/dev/null 2>&1; then
        noyau_recent=$(rpm -q kernel --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null | sort -V | tail -1)
    fi
    [[ -z "$noyau_recent" ]] && return 1
    # uname affiche parfois un suffixe absent du nom de paquet
    if [[ "$noyau_courant" != "$noyau_recent"* ]] && [[ "$noyau_recent" != "$noyau_courant"* ]]; then
        local plus_recent
        plus_recent=$(printf '%s\n%s\n' "$noyau_courant" "$noyau_recent" | sort -V | tail -1)
        [[ "$plus_recent" == "$noyau_recent" ]] && return 0
    fi
    return 1
}

verifier_marqueur() {
    [[ -f /var/run/reboot-required || -f /run/reboot-required ]] && return 0
    if command -v needs-restarting >/dev/null 2>&1; then
        timeout "$delai" needs-restarting -r >/dev/null 2>&1 || return 0
    fi
    return 1
}

# Modules chargés dont la version diffère du fichier installé pour le noyau
# courant : « nom chargée→installée » séparés par des espaces
lister_modules_obsoletes() {
    local modinfo_bin d m charge installe liste=""
    modinfo_bin=$(command -v modinfo || echo /sbin/modinfo)
    [[ -x "$modinfo_bin" ]] || return 0
    for d in /sys/module/*/version; do
        [[ -r "$d" ]] || continue
        m=$(basename "$(dirname "$d")")
        charge=$(<"$d")
        installe=$(timeout "$delai" "$modinfo_bin" -F version "$m" 2>/dev/null | head -1)
        [[ -n "$installe" && "$charge" != "$installe" ]] && liste+="${m} ${charge}→${installe} "
    done
    echo "${liste% }"
}

compter_bibliotheques() {
    command -v lsof >/dev/null 2>&1 || { echo 0; return; }
    timeout "$delai" lsof -n 2>/dev/null | grep -c 'DEL.*lib' || echo 0
}

case "$mode" in
    noyau)
        if verifier_noyau; then
            echo "WARNING - ${libelle} : noyau ${noyau_recent} installé, ${noyau_courant} en cours | 'redemarrage_requis'=1;;;0;1"
            exit $WARNING
        fi
        echo "OK - ${libelle} : noyau ${noyau_courant} à jour | 'redemarrage_requis'=0;;;0;1"
        exit $OK
        ;;
    marqueur)
        if verifier_marqueur; then
            paquets=$(cat /var/run/reboot-required.pkgs /run/reboot-required.pkgs 2>/dev/null | sort -u | paste -sd' ' - | cut -c1-140)
            echo "WARNING - ${libelle} : redémarrage demandé par la distribution — ${paquets:-cause non détaillée} | 'redemarrage_requis'=1;;;0;1"
            exit $WARNING
        fi
        echo "OK - ${libelle} : aucun marqueur de redémarrage | 'redemarrage_requis'=0;;;0;1"
        exit $OK
        ;;
    modules)
        modules=$(lister_modules_obsoletes)
        if [[ -n "$modules" ]]; then
            echo "WARNING - ${libelle} : module(s) chargé(s) plus ancien(s) que la version installée : ${modules} | 'redemarrage_requis'=1;;;0;1"
            exit $WARNING
        fi
        echo "OK - ${libelle} : modules chargés à jour | 'redemarrage_requis'=0;;;0;1"
        exit $OK
        ;;
    bibliotheques)
        nombre=$(compter_bibliotheques)
        perfdata="'bibliotheques_obsoletes'=${nombre};1;50;0"
        if [[ "${nombre:-0}" -gt 50 ]]; then
            echo "WARNING - ${libelle} : ${nombre} descripteur(s) sur des bibliothèques supprimées | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${libelle} : ${nombre} descripteur(s) sur des bibliothèques supprimées | ${perfdata}"
        exit $OK
        ;;
    complet) ;;
    *) echo "UNKNOWN - Mode inconnu : ${mode} (complet, noyau, marqueur, modules, bibliotheques)"; exit $UNKNOWN ;;
esac

verifier_noyau && raisons+="noyau ${noyau_recent} installé / "
if verifier_marqueur; then
    paquets=$(cat /var/run/reboot-required.pkgs /run/reboot-required.pkgs 2>/dev/null | sort -u | wc -l)
    raisons+="marqueur de la distribution (${paquets} paquet(s)) / "
fi
modules=$(lister_modules_obsoletes)
# Un même pilote charge plusieurs modules (nvidia, nvidia_drm…) : noms listés,
# versions données une fois
if [[ -n "$modules" ]]; then
    noms=$(awk '{ for (i = 1; i <= NF; i += 2) printf "%s%s", (i > 1 ? ", " : ""), $i }' <<< "$modules")
    raisons+="module(s) à recharger : ${noms} ($(awk '{ print $2 }' <<< "$modules")) / "
fi

# Depuis combien de temps la machine tourne : sert à mesurer l'ancienneté du besoin
demarrage=$(awk '{ printf "%d", $1 }' /proc/uptime 2>/dev/null)
jours_uptime=$(( ${demarrage:-0} / 86400 ))
perfdata="'redemarrage_requis'=$([[ -n "$raisons" ]] && echo 1 || echo 0);;;0;1 'uptime_jours'=${jours_uptime};;;0"

if [[ -n "$raisons" ]]; then
    # Au-delà de la tolérance, un redémarrage repoussé devient un vrai risque
    if [[ "$jours_tolerance" -gt 0 && "$jours_uptime" -gt "$jours_tolerance" ]]; then
        echo "CRITICAL - ${libelle} : ${raisons% / } — machine en service depuis ${jours_uptime} jour(s) | ${perfdata}"
        exit $CRITICAL
    fi
    echo "WARNING - ${libelle} : ${raisons% / } — machine en service depuis ${jours_uptime} jour(s) | ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : aucun redémarrage nécessaire, noyau ${noyau_courant}, ${jours_uptime} jour(s) d'activité | ${perfdata}"
exit $OK
