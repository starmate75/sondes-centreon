#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kernel_panic.sh
# Description : Recherche les traces d'instabilité du noyau : panic, oops, call
#               trace et arrêts brutaux, dans le journal courant comme dans les
#               démarrages précédents
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_kernel_panic.sh [-m <courant|precedents|vidages>]
#               [-n <nb_demarrages>] [-d <repertoire_vidages>] [-w <warn>]
#               [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly MOTIF="Kernel panic|kernel BUG|Oops:|general protection fault|call trace|BUG: unable to handle"

mode="courant"
nb_demarrages=5
repertoire_vidages="/var/crash"
seuil_warning=1
seuil_critical=1
libelle="Stabilité du noyau"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        courant     traces d'instabilité depuis le démarrage actuel (défaut)
        precedents  arrêts brutaux parmi les -n derniers démarrages
        vidages     fichiers de vidage mémoire présents sur le disque
  -n  Nombre de démarrages analysés (mode precedents, défaut 5)
  -d  Répertoire des vidages mémoire (défaut ${repertoire_vidages})
  -w  Seuil warning (défaut 1)
  -c  Seuil critical (défaut 1)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "m:n:d:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) nb_demarrages="$OPTARG" ;;
        d) repertoire_vidages="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

case "$mode" in
    courant)
        command -v journalctl >/dev/null 2>&1 || { echo "UNKNOWN - journalctl introuvable"; exit $UNKNOWN; }
        journal=$(timeout "$delai" journalctl -k -b 0 -q --no-pager 2>/dev/null)
        # Le noyau journalise toujours son démarrage : un journal vide est illisible, pas sain
        [[ -z "$journal" ]] && { echo "UNKNOWN - ${libelle} : journal du noyau vide ou illisible par $(id -un) (groupe systemd-journal requis)"; exit $UNKNOWN; }
        sortie=$(grep -iE "$MOTIF" <<< "$journal")
        nombre=$(grep -c . <<< "$sortie")
        derniere=$(tail -1 <<< "$sortie" | tr '|' '/' | cut -c1-150)
        perfdata="'traces'=${nombre};${seuil_warning};${seuil_critical};0"

        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre} trace(s) d'instabilité depuis le démarrage — ${derniere} | ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre} trace(s) d'instabilité depuis le démarrage — ${derniere} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : aucune trace d'instabilité depuis le démarrage | ${perfdata}"
        exit $OK
        ;;

    precedents)
        command -v journalctl >/dev/null 2>&1 || { echo "UNKNOWN - journalctl introuvable"; exit $UNKNOWN; }
        demarrages=$(timeout "$delai" journalctl --list-boots --no-pager 2>/dev/null | tail -n "$nb_demarrages" | awk '{print $1}')
        [[ -z "$demarrages" ]] && { echo "UNKNOWN - ${libelle} : historique des démarrages indisponible"; exit $UNKNOWN; }

        brutaux=0; analyses=0; detail=""
        while IFS= read -r identifiant; do
            [[ -z "$identifiant" ]] && continue
            analyses=$((analyses + 1))
            [[ "$identifiant" == "0" ]] && continue
            # Un arrêt propre journalise systématiquement l'extinction du système
            fin=$(timeout "$delai" journalctl -b "$identifiant" --no-pager 2>/dev/null | tail -5)
            if ! echo "$fin" | grep -qiE 'Reached target.*(Power-Off|Shutdown|Reboot)|Shutting down|systemd-shutdown'; then
                brutaux=$((brutaux + 1))
                detail+="démarrage ${identifiant} "
            fi
        done <<< "$demarrages"

        perfdata="'arrets_brutaux'=${brutaux};${seuil_warning};${seuil_critical};0 'demarrages_analyses'=${analyses};;;0"
        if [[ "$brutaux" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${brutaux}/${analyses} arrêt(s) brutal(aux) — ${detail}| ${perfdata}"; exit $CRITICAL
        elif [[ "$brutaux" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${brutaux}/${analyses} arrêt(s) brutal(aux) — ${detail}| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${analyses} démarrage(s) analysé(s), aucun arrêt brutal | ${perfdata}"
        exit $OK
        ;;

    vidages)
        if [[ ! -d "$repertoire_vidages" ]]; then
            echo "OK - ${libelle} : aucun répertoire de vidage mémoire (${repertoire_vidages} absent) | 'vidages'=0;;;0"
            exit $OK
        fi
        # Les fichiers .crash d'apport sont des plantages applicatifs (Ubuntu) :
        # seuls les vmcore de kdump témoignent d'un effondrement du noyau
        nombre=$(find "$repertoire_vidages" -maxdepth 2 \( -name 'vmcore*' -o -name 'dmesg.*' \) 2>/dev/null | wc -l)
        recent=$(find "$repertoire_vidages" -maxdepth 2 \( -name 'vmcore*' -o -name 'dmesg.*' \) -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)
        applicatifs=$(find "$repertoire_vidages" -maxdepth 2 -name '*.crash' 2>/dev/null | wc -l)
        perfdata="'vidages_noyau'=${nombre};${seuil_warning};${seuil_critical};0 'plantages_applicatifs'=${applicatifs:-0};;;0"

        # Un vidage mémoire signifie que le noyau s'est effondré et a laissé une trace
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre} vidage(s) mémoire dans ${repertoire_vidages} — ${recent} | ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre} vidage(s) mémoire dans ${repertoire_vidages} | ${perfdata}"; exit $WARNING
        fi
        complement=""
        [[ "${applicatifs:-0}" -gt 0 ]] && complement=" (${applicatifs} plantage(s) applicatif(s), sans rapport avec le noyau)"
        echo "OK - ${libelle} : aucun vidage mémoire du noyau${complement} | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (courant, precedents, vidages)"
        exit $UNKNOWN
        ;;
esac
