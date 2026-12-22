#!/usr/bin/env bash
# =============================================================================
# NOM         : check_varnish.sh
# DESCRIPTION : Vérifie les statistiques de cache Varnish (hit ratio, backend)
# USAGE       : check_varnish.sh [-w <warn_pct>] [-c <crit_pct>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# EXIT CODES  : 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN
# NOTE        : Les seuils de hit ratio sont inversés :
#               WARNING si hit ratio < seuil_warning
#               CRITICAL si hit ratio < seuil_critical
# EXEMPLES    :
#   check_varnish.sh
#   check_varnish.sh -w 80 -c 60
#   check_varnish.sh -w 90 -c 70 -t 10
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (warn=80%, crit=60%) :
#   ./check_varnish.sh
#
#   Avec seuils personnalisés :
#   ./check_varnish.sh -w 90 -c 70 -t 10
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_varnish.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_varnish]=/usr/lib/nagios/plugins/check_varnish.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_varnish -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_varnish : /usr/lib/nagios/plugins/check_varnish.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_varnish!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# --- Constantes Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
TIMEOUT=10
# Seuils inversés : alerte si hit ratio INFÉRIEUR au seuil
seuil_warning=80
seuil_critical=60

# --- Gestion des options ---
usage() {
    echo "Usage: $(basename "$0") [-w <warn_pct>] [-c <crit_pct>] [-t <timeout>]"
    echo "  -w  Seuil WARNING : alerte si hit ratio < W% (défaut: 80)"
    echo "  -c  Seuil CRITICAL : alerte si hit ratio < C% (défaut: 60)"
    echo "  -t  Timeout en secondes (défaut: 10)"
    echo "  -h  Affiche cette aide"
    exit "${UNKNOWN}"
}

while getopts "w:c:t:h" opt; do
    case "${opt}" in
        w) seuil_warning="${OPTARG}" ;;
        c) seuil_critical="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

# --- Validation des seuils ---
if ! [[ "${seuil_warning}" =~ ^[0-9]+$ ]] || ! [[ "${seuil_critical}" =~ ^[0-9]+$ ]]; then
    echo "UNKNOWN - Les seuils doivent être des entiers positifs"
    exit "${UNKNOWN}"
fi

if [[ "${seuil_critical}" -ge "${seuil_warning}" ]]; then
    echo "UNKNOWN - Le seuil CRITICAL (${seuil_critical}%) doit être inférieur au seuil WARNING (${seuil_warning}%)"
    exit "${UNKNOWN}"
fi

# --- Vérification de la disponibilité de varnishstat ---
if ! command -v varnishstat &>/dev/null; then
    echo "UNKNOWN - Commande 'varnishstat' introuvable — Varnish est-il installé ?"
    exit "${UNKNOWN}"
fi

# --- Récupération des statistiques Varnish ---
sortie_varnish=$(timeout "${TIMEOUT}" varnishstat -1 2>/dev/null)
code_retour=$?

if [[ "${code_retour}" -eq 124 ]]; then
    echo "UNKNOWN - Timeout dépassé (${TIMEOUT}s) lors de l'exécution de 'varnishstat'"
    exit "${UNKNOWN}"
fi

if [[ "${code_retour}" -ne 0 ]] || [[ -z "${sortie_varnish}" ]]; then
    echo "CRITICAL - Impossible de récupérer les statistiques Varnish (varnishd en cours d'exécution ?)"
    exit "${CRITICAL}"
fi

# --- Extraction des métriques ---
# Format varnishstat -1 : NOM   VALEUR   VALEUR_PAR_SEC   DESCRIPTION

# Hits cache
cache_hit=$(awk         '/^MAIN\.cache_hit[[:space:]]/         {print $2; exit}' <<< "${sortie_varnish}")
# Misses cache
cache_miss=$(awk        '/^MAIN\.cache_miss[[:space:]]/        {print $2; exit}' <<< "${sortie_varnish}")
# Backend unhealthy
backend_unhealthy=$(awk '/^MAIN\.backend_unhealthy[[:space:]]/ {print $2; exit}' <<< "${sortie_varnish}")

if [[ -z "${cache_hit}" || -z "${cache_miss}" ]]; then
    echo "UNKNOWN - Compteurs MAIN.cache_hit et MAIN.cache_miss absents de varnishstat"
    exit "${UNKNOWN}"
fi

# Valeurs par défaut si non trouvées
cache_hit="${cache_hit:-0}"
cache_miss="${cache_miss:-0}"
backend_unhealthy="${backend_unhealthy:-0}"

# Suppression des éventuels espaces
cache_hit=$(echo "${cache_hit}" | tr -d ' ')
cache_miss=$(echo "${cache_miss}" | tr -d ' ')
backend_unhealthy=$(echo "${backend_unhealthy}" | tr -d ' ')

# MAIN.backend_unhealthy cumule depuis le démarrage les connexions refusées parce que
# le backend est hors service : seul ce qui s'ajoute entre deux contrôles est une panne.
# Compteur en baisse = varnishd redémarré, sa valeur entière est alors récente
fichier_etat="/var/tmp/check_varnish_$(id -u).etat"
refus_precedents=""
[[ -r "${fichier_etat}" ]] && read -r refus_precedents < "${fichier_etat}"
if ! [[ "${refus_precedents}" =~ ^[0-9]+$ ]]; then
    refus_recents=0
elif (( backend_unhealthy >= refus_precedents )); then
    refus_recents=$(( backend_unhealthy - refus_precedents ))
else
    refus_recents="${backend_unhealthy}"
fi
echo "${backend_unhealthy}" 2>/dev/null > "${fichier_etat}" || {
    echo "UNKNOWN - Écriture impossible dans ${fichier_etat}"
    exit "${UNKNOWN}"
}

# --- Calcul du hit ratio ---
total_requetes=$(( cache_hit + cache_miss ))

if [[ "${total_requetes}" -eq 0 ]]; then
    hit_ratio=100
    msg_hit="Aucune requête enregistrée (compteurs à zéro)"
else
    # Calcul en pourcentage entier
    hit_ratio=$(( cache_hit * 100 / total_requetes ))
    msg_hit="Hit ratio: ${hit_ratio}%"
fi

# --- Perfdata ---
perfdata="'hit_ratio'=${hit_ratio}%;${seuil_warning};${seuil_critical};0;100 'cache_hit'=${cache_hit} 'cache_miss'=${cache_miss} 'refus_backend'=${refus_recents};;1;0"

# --- Vérification : backend unhealthy ---
if [[ "${refus_recents}" -gt 0 ]]; then
    echo "CRITICAL - ${refus_recents} requête(s) refusée(s) depuis le dernier contrôle, backend déclaré défaillant ! ${msg_hit} (Hit: ${cache_hit}, Miss: ${cache_miss}) | ${perfdata}"
    exit "${CRITICAL}"
fi

# --- Évaluation du hit ratio (seuils inversés) ---
if [[ "${hit_ratio}" -lt "${seuil_critical}" ]]; then
    echo "CRITICAL - ${msg_hit} trop faible (< ${seuil_critical}%) — Hit: ${cache_hit}, Miss: ${cache_miss} | ${perfdata}"
    exit "${CRITICAL}"
elif [[ "${hit_ratio}" -lt "${seuil_warning}" ]]; then
    echo "WARNING - ${msg_hit} faible (< ${seuil_warning}%) — Hit: ${cache_hit}, Miss: ${cache_miss} | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - ${msg_hit} — Hit: ${cache_hit}, Miss: ${cache_miss}, aucun refus de backend | ${perfdata}"
    exit "${OK}"
fi
