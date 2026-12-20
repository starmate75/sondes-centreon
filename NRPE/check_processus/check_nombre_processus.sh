#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nombre_processus.sh
# Description : Vérifie le nombre total de processus du système
# Date        : 2026-10-02
# Version     : 1.0
# Usage       : ./check_nombre_processus.sh [-w <warn>] [-c <crit>] [-p <top>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le comptage lit /proc directement (un répertoire numérique = un processus) :
# aucune dépendance à ps, et le résultat ne varie pas selon l'utilisateur qui
# lance la sonde (nagios, centreon-monitoring-agent). En alerte, les commandes
# les plus représentées sont listées pour désigner le responsable.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (warn=600, crit=800) :
#   ./check_nombre_processus.sh
#
#   Avec seuils personnalisés :
#   ./check_nombre_processus.sh -w 400 -c 600
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_nombre_processus.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_nombre_processus]=/usr/lib/nagios/plugins/check_nombre_processus.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_nombre_processus -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Commande Centreon (exécutée par l'agent sur l'hôte) :
#   /usr/lib/nagios/plugins/check_nombre_processus.sh -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=600
seuil_critical=800
top_n=5

usage() {
    echo "Usage: $(basename "$0") [-w <warn>] [-c <crit>] [-p <top>]"
    echo "  -w  Seuil WARNING en nombre de processus   (défaut: ${seuil_warning})"
    echo "  -c  Seuil CRITICAL en nombre de processus  (défaut: ${seuil_critical})"
    echo "  -p  Nombre de commandes listées en alerte  (défaut: ${top_n})"
    exit "${UNKNOWN}"
}

while getopts "w:c:p:h" opt; do
    case "${opt}" in
        w) seuil_warning="${OPTARG}" ;;
        c) seuil_critical="${OPTARG}" ;;
        p) top_n="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit "${UNKNOWN}" ;;
    esac
done

for valeur in "${seuil_warning}" "${seuil_critical}" "${top_n}"; do
    [[ "${valeur}" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Seuil non numérique : ${valeur}"; exit "${UNKNOWN}"; }
done

[[ -d /proc/1 ]] || { echo "UNKNOWN - /proc inaccessible"; exit "${UNKNOWN}"; }

# --- Comptage : un sous-répertoire numérique de /proc par processus ---
total=0
for entree in /proc/[0-9]*; do
    [[ -d "${entree}" ]] && total=$((total + 1))
done

[[ "${total}" -gt 0 ]] || { echo "UNKNOWN - Aucun processus compté"; exit "${UNKNOWN}"; }

# --- États (R, S, D, Z…) : le 3e champ de /proc/<pid>/stat après la parenthèse fermante ---
zombies=0
non_interruptibles=0
for fichier in /proc/[0-9]*/stat; do
    etat=$(sed -E 's/.*\) ([A-Z]).*/\1/' "${fichier}" 2>/dev/null) || continue
    case "${etat}" in
        Z) zombies=$((zombies + 1)) ;;
        D) non_interruptibles=$((non_interruptibles + 1)) ;;
    esac
done

perfdata="'processus'=${total};${seuil_warning};${seuil_critical};0; 'zombies'=${zombies};;;0; 'non_interruptibles'=${non_interruptibles};;;0;"
message="${total} processus (zombies : ${zombies}, en attente disque : ${non_interruptibles})"

# --- En alerte : commandes les plus représentées ---
detail_top() {
    cat /proc/[0-9]*/comm 2>/dev/null | sort | uniq -c | sort -rn | head -n "${top_n}" \
        | awk '{n=$1; $1=""; sub(/^ /,""); printf "%s%s (%s)", (NR>1?", ":""), $0, n}'
}

if [[ "${total}" -ge "${seuil_critical}" ]]; then
    echo "CRITICAL - ${message} | ${perfdata}"
    echo "Commandes les plus nombreuses : $(detail_top)"
    exit "${CRITICAL}"
elif [[ "${total}" -ge "${seuil_warning}" ]]; then
    echo "WARNING - ${message} | ${perfdata}"
    echo "Commandes les plus nombreuses : $(detail_top)"
    exit "${WARNING}"
else
    echo "OK - ${message} | ${perfdata}"
    exit "${OK}"
fi
