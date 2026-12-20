#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_psi.sh
# Description : Lit les indicateurs de contention du noyau (Pressure Stall
#               Information) : temps pendant lequel des tâches attendent le CPU,
#               la mémoire ou les entrées-sorties. Détecte la saturation avant
#               que les moyennes de charge ne bougent
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_psi.sh [-m <cpu|memoire|io>] [-p <some|full>]
#               [-f <10|60|300>] [-w <warn>] [-c <crit>] [-l <libelle>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly REPERTOIRE_PSI="/proc/pressure"

mode="cpu"
portee="some"
fenetre="60"
seuil_warning=""
seuil_critical=""
libelle=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Ressource : cpu (défaut), memoire, io
  -p  Portée :
        some tâches en attente, même si d'autres avancent (défaut)
        full toutes les tâches bloquées, machine à l'arrêt
  -f  Fenêtre de moyenne : 10, 60 (défaut) ou 300 secondes
  -w  Seuil warning en pourcentage de temps sous contention
  -c  Seuil critical
  -l  Libellé affiché dans la sortie

Nécessite un noyau 4.20 ou plus récent avec CONFIG_PSI activé.
AIDE
}

while getopts "m:p:f:w:c:l:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        p) portee="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ ! -d "$REPERTOIRE_PSI" ]] && { echo "UNKNOWN - PSI indisponible : noyau trop ancien ou CONFIG_PSI désactivé"; exit $UNKNOWN; }

case "$mode" in
    cpu)     fichier="${REPERTOIRE_PSI}/cpu";    etiquette="CPU" ;;
    memoire) fichier="${REPERTOIRE_PSI}/memory"; etiquette="mémoire" ;;
    io)      fichier="${REPERTOIRE_PSI}/io";     etiquette="entrées-sorties" ;;
    *) echo "UNKNOWN - Ressource inconnue : ${mode} (cpu, memoire, io)"; exit $UNKNOWN ;;
esac

case "$portee" in
    some|full) ;;
    *) echo "UNKNOWN - Portée inconnue : ${portee} (some, full)"; exit $UNKNOWN ;;
esac
case "$fenetre" in
    10|60|300) ;;
    *) echo "UNKNOWN - Fenêtre inconnue : ${fenetre} (10, 60, 300)"; exit $UNKNOWN ;;
esac

[[ ! -r "$fichier" ]] && { echo "UNKNOWN - ${fichier} illisible"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Contention ${etiquette}"

# La ligne « full » n'existe pas pour le CPU sur les noyaux anciens
ligne=$(grep -m1 "^${portee} " "$fichier" 2>/dev/null)
if [[ -z "$ligne" ]]; then
    echo "UNKNOWN - ${libelle} : portée ${portee} non publiée pour ${etiquette}"
    exit $UNKNOWN
fi

valeur=$(echo "$ligne" | grep -oE "avg${fenetre}=[0-9.]+" | cut -d= -f2)
[[ -z "$valeur" ]] && { echo "UNKNOWN - ${libelle} : moyenne sur ${fenetre}s illisible"; exit $UNKNOWN; }

# Des seuils par défaut différenciés : la contention mémoire fait bien plus mal que le CPU
if [[ -z "$seuil_warning" ]]; then
    case "$mode" in
        cpu)     seuil_warning=30 ;;
        memoire) seuil_warning=10 ;;
        io)      seuil_warning=20 ;;
    esac
fi
if [[ -z "$seuil_critical" ]]; then
    case "$mode" in
        cpu)     seuil_critical=60 ;;
        memoire) seuil_critical=30 ;;
        io)      seuil_critical=50 ;;
    esac
fi

avg10=$(echo "$ligne" | grep -oE 'avg10=[0-9.]+' | cut -d= -f2)
avg60=$(echo "$ligne" | grep -oE 'avg60=[0-9.]+' | cut -d= -f2)
avg300=$(echo "$ligne" | grep -oE 'avg300=[0-9.]+' | cut -d= -f2)
perfdata="'pression'=${valeur}%;${seuil_warning};${seuil_critical};0;100 'avg10'=${avg10}%;;;0;100 'avg60'=${avg60}%;;;0;100 'avg300'=${avg300}%;;;0;100"

if awk -v v="$valeur" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
    echo "CRITICAL - ${libelle} : ${valeur}% du temps en attente sur ${fenetre}s (${portee}) | ${perfdata}"
    exit $CRITICAL
elif awk -v v="$valeur" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
    echo "WARNING - ${libelle} : ${valeur}% du temps en attente sur ${fenetre}s (${portee}) | ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${valeur}% du temps en attente sur ${fenetre}s (${portee}) | ${perfdata}"
exit $OK
