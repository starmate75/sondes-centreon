#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_selinux_apparmor.sh
# Description : Vérifie que le contrôle d'accès obligatoire est actif et
#               appliqué : mode de SELinux ou d'AppArmor, profils en plainte et
#               refus récents
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_selinux_apparmor.sh [-m <mode|profils|refus>]
#               [-H <heures>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="mode"
heures=24
seuil_warning=""
seuil_critical=""
libelle="Contrôle d'accès"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        mode    mécanisme actif et réellement appliqué (défaut)
        profils profils chargés et profils en simple observation
        refus   refus d'accès relevés sur les dernières heures
  -H  Période analysée en heures (mode refus, défaut 24)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Détecte automatiquement SELinux (RHEL) ou AppArmor (Debian/Ubuntu).
AIDE
}

while getopts "m:H:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        H) heures="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

mecanisme=""
if command -v getenforce >/dev/null 2>&1; then
    mecanisme="selinux"
elif command -v aa-status >/dev/null 2>&1 || [[ -d /sys/kernel/security/apparmor ]]; then
    mecanisme="apparmor"
else
    echo "UNKNOWN - ${libelle} : ni SELinux ni AppArmor détectés sur ce système"
    exit $UNKNOWN
fi

case "$mode" in
    mode)
        if [[ "$mecanisme" == "selinux" ]]; then
            etat=$(timeout "$delai" getenforce 2>/dev/null)
            perfdata="'applique'=$([[ "$etat" == "Enforcing" ]] && echo 1 || echo 0);;;0;1"
            case "$etat" in
                Enforcing)
                    echo "OK - ${libelle} : SELinux en mode Enforcing | ${perfdata}"; exit $OK ;;
                Permissive)
                    # En Permissive, les violations sont journalisées mais rien n'est bloqué
                    echo "WARNING - ${libelle} : SELinux en mode Permissive, aucune règle n'est appliquée | ${perfdata}"; exit $WARNING ;;
                Disabled)
                    echo "CRITICAL - ${libelle} : SELinux désactivé | ${perfdata}"; exit $CRITICAL ;;
                *)
                    echo "UNKNOWN - ${libelle} : état SELinux illisible (${etat:-vide})"; exit $UNKNOWN ;;
            esac
        fi

        if [[ ! -r /sys/module/apparmor/parameters/enabled ]]; then
            echo "CRITICAL - ${libelle} : module AppArmor absent du noyau | 'applique'=0;;;0;1"
            exit $CRITICAL
        fi
        actif=$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null)
        if [[ "$actif" != "Y" ]]; then
            echo "CRITICAL - ${libelle} : AppArmor désactivé | 'applique'=0;;;0;1"
            exit $CRITICAL
        fi
        sortie=$(timeout "$delai" sudo -n aa-status 2>/dev/null)
        if [[ -z "$sortie" ]]; then
            echo "OK - ${libelle} : AppArmor actif (détail des profils inaccessible sans droits root) | 'applique'=1;;;0;1"
            exit $OK
        fi
        appliques=$(echo "$sortie" | grep -oE '[0-9]+ profiles are in enforce mode' | grep -oE '^[0-9]+')
        plaintes=$(echo "$sortie" | grep -oE '[0-9]+ profiles are in complain mode' | grep -oE '^[0-9]+')
        perfdata="'applique'=1;;;0;1 'profils_enforce'=${appliques:-0};;;0 'profils_complain'=${plaintes:-0};;;0"
        echo "OK - ${libelle} : AppArmor actif, ${appliques:-0} profil(s) appliqué(s), ${plaintes:-0} en observation | ${perfdata}"
        exit $OK
        ;;

    profils)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=10
        if [[ "$mecanisme" == "selinux" ]]; then
            command -v semodule >/dev/null 2>&1 || { echo "UNKNOWN - ${libelle} : semodule introuvable"; exit $UNKNOWN; }
            charges=$(timeout "$delai" sudo -n semodule -l 2>/dev/null | grep -c .)
            [[ "${charges:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : liste des modules SELinux inaccessible (droits root)"; exit $UNKNOWN; }
            echo "OK - ${libelle} : ${charges} module(s) SELinux chargé(s) | 'profils_charges'=${charges};;;0"
            exit $OK
        fi

        sortie=$(timeout "$delai" sudo -n aa-status 2>/dev/null)
        [[ -z "$sortie" ]] && { echo "UNKNOWN - ${libelle} : aa-status inaccessible (droits root nécessaires)"; exit $UNKNOWN; }
        charges=$(echo "$sortie" | grep -oE '[0-9]+ profiles are loaded' | grep -oE '^[0-9]+')
        plaintes=$(echo "$sortie" | grep -oE '[0-9]+ profiles are in complain mode' | grep -oE '^[0-9]+')
        perfdata="'profils_complain'=${plaintes:-0};${seuil_warning};${seuil_critical};0 'profils_charges'=${charges:-0};;;0"

        # Un profil en complain n'empêche rien : il journalise seulement
        if [[ "${plaintes:-0}" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${plaintes}/${charges} profil(s) en simple observation | ${perfdata}"; exit $CRITICAL
        elif [[ "${plaintes:-0}" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${plaintes}/${charges} profil(s) en simple observation | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${charges} profil(s) chargé(s), tous appliqués | ${perfdata}"
        exit $OK
        ;;

    refus)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=50
        command -v journalctl >/dev/null 2>&1 || { echo "UNKNOWN - journalctl introuvable"; exit $UNKNOWN; }
        if [[ "$mecanisme" == "selinux" ]] && pgrep -x auditd >/dev/null 2>&1; then
            # Avec auditd, les refus SELinux vont dans audit.log et non dans le journal du noyau
            brut=$(LC_ALL=C timeout "$delai" sudo -n ausearch -m AVC,USER_AVC --raw 2>&1)
            if [[ $? -ne 0 ]] && ! grep -q '<no matches>' <<< "$brut"; then
                echo "UNKNOWN - ${libelle} : ausearch inaccessible, droits root nécessaires ($(head -1 <<< "$brut" | cut -c1-100))"
                exit $UNKNOWN
            fi
            sortie=$(awk -v limite="$(( $(date +%s) - heures * 3600 ))" '
                /avc: *denied/ && match($0, /audit\([0-9]+/) && substr($0, RSTART + 6, RLENGTH - 6) + 0 >= limite' <<< "$brut")
        else
            # Sans droit de lecture, journalctl rend une liste vide et non une erreur
            [[ -z "$(timeout 10 journalctl -q -n 1 _PID=1 --no-pager 2>/dev/null)" ]] && { echo "UNKNOWN - ${libelle} : journal du noyau illisible par $(id -un) (groupe systemd-journal)"; exit $UNKNOWN; }
            motif='apparmor="DENIED"'
            [[ "$mecanisme" == "selinux" ]] && motif='avc: *denied'
            sortie=$(timeout "$delai" journalctl -k --since "${heures} hours ago" --no-pager 2>/dev/null | grep -E "$motif")
        fi
        nombre=$(echo "$sortie" | grep -c .)
        [[ -z "$sortie" ]] && nombre=0
        derniere=$(echo "$sortie" | tail -1 | cut -c1-140)
        perfdata="'refus'=${nombre};${seuil_warning};${seuil_critical};0"

        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre} refus sur ${heures}h — ${derniere} | ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre} refus sur ${heures}h — ${derniere} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : aucun refus d'accès sur ${heures}h | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (mode, profils, refus)"
        exit $UNKNOWN
        ;;
esac
