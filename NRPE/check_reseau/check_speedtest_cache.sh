#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_speedtest_cache.sh
# Description : Contrôle le débit Internet en LISANT le cache produit par
#               mesure_speedtest.sh (cron 04h00). Ne lance JAMAIS de speedtest.
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_speedtest_cache.sh -w <warn Mb/s> -c <crit Mb/s>
#                                          [-W <warn montant>] [-C <crit montant>]
#                                          [-a <âge max en heures>] [-f <cache>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# -----------------------------------------------------------------------------
# ⚠️ Cette sonde est volontairement PASSIVE vis-à-vis du réseau : elle ne
#    consomme aucune bande passante. Le test réel (qui sature la ligne ~40 s)
#    est fait une fois par nuit par /usr/local/bin/mesure_speedtest.sh.
#    Ne JAMAIS appeler speedtest directement depuis un check actif Centreon :
#    cela sature la ligne en permanence et fait tomber tout le réseau.
#
#   --- Intégration Centreon (exécution locale sur le poller) ---
#   Commande Centreon :
#   $USER1$/check_speedtest_cache.sh -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$ -a $_SERVICEAGEMAX$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

fichier_cache="/var/lib/centreon/speedtest/resultat.json"
seuil_warning=""
seuil_critical=""
seuil_warning_montant=""
seuil_critical_montant=""
age_max_heures=30

usage() {
    echo "Usage: $(basename "$0") -w <warn Mb/s> -c <crit Mb/s> [-W <warn montant>] [-C <crit montant>] [-a <heures>] [-f <cache>]"
    echo "  -w  Seuil WARNING  débit descendant en Mb/s (alerte si INFÉRIEUR)"
    echo "  -c  Seuil CRITICAL débit descendant en Mb/s (alerte si INFÉRIEUR)"
    echo "  -W  Seuil WARNING  débit montant en Mb/s (optionnel)"
    echo "  -C  Seuil CRITICAL débit montant en Mb/s (optionnel)"
    echo "  -a  Âge maximum de la mesure en heures avant UNKNOWN (défaut: ${age_max_heures})"
    echo "  -f  Fichier cache JSON (défaut: ${fichier_cache})"
    exit $UNKNOWN
}

while getopts "w:c:W:C:a:f:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        W) seuil_warning_montant="$OPTARG" ;;
        C) seuil_critical_montant="$OPTARG" ;;
        a) age_max_heures="$OPTARG" ;;
        f) fichier_cache="$OPTARG" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "${seuil_warning}"  ]] && { echo "UNKNOWN - Seuil warning manquant (-w)";  exit $UNKNOWN; }
[[ -z "${seuil_critical}" ]] && { echo "UNKNOWN - Seuil critical manquant (-c)"; exit $UNKNOWN; }

command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

if [[ ! -r "${fichier_cache}" ]]; then
    echo "UNKNOWN - Aucune mesure disponible : cache illisible (${fichier_cache}) — le test tourne à 04h00"
    exit $UNKNOWN
fi

contenu=$(cat "${fichier_cache}" 2>/dev/null) || { echo "UNKNOWN - Lecture du cache impossible"; exit $UNKNOWN; }

if ! printf '%s' "${contenu}" | jq -e '.download.bandwidth and .upload.bandwidth' >/dev/null 2>&1; then
    echo "UNKNOWN - Cache invalide ou incomplet (${fichier_cache})"
    exit $UNKNOWN
fi

# Débits Ookla en octets/s → bits/s (×8), puis Mb/s pour l'affichage et les seuils
descendant_bps=$(printf '%s' "${contenu}" | jq -r '.download.bandwidth * 8 | floor')
montant_bps=$(printf '%s'    "${contenu}" | jq -r '.upload.bandwidth   * 8 | floor')
latence=$(printf '%s'        "${contenu}" | jq -r '.ping.latency // 0')
jitter=$(printf '%s'         "${contenu}" | jq -r '.ping.jitter  // 0')
perte=$(printf '%s'          "${contenu}" | jq -r '.packetLoss   // 0')
horodatage=$(printf '%s'     "${contenu}" | jq -r '.timestamp    // empty')

descendant_mbps=$(awk -v v="${descendant_bps}" 'BEGIN { printf "%.1f", v / 1000000 }')
montant_mbps=$(awk    -v v="${montant_bps}"    'BEGIN { printf "%.1f", v / 1000000 }')

# Âge de la mesure : une mesure trop vieille signifie que le cron ne tourne plus
date_mesure=""
[[ -n "${horodatage}" ]] && date_mesure=$(date -d "${horodatage}" +%s 2>/dev/null)
if [[ -z "${date_mesure}" ]]; then
    echo "UNKNOWN - Date de mesure absente ou illisible dans ${fichier_cache}"
    exit $UNKNOWN
fi
age_secondes=$(( $(date +%s) - date_mesure ))
[[ ${age_secondes} -lt 0 ]] && age_secondes=0
age_heures=$(awk -v s="${age_secondes}" 'BEGIN { printf "%.1f", s / 3600 }')

# Seuils exprimés en Mb/s → convertis en bits/s pour les perfdata (alerte si INFÉRIEUR : range "x:")
warning_bps=$(awk  -v v="${seuil_warning}"  'BEGIN { printf "%d", v * 1000000 }')
critical_bps=$(awk -v v="${seuil_critical}" 'BEGIN { printf "%d", v * 1000000 }')

perfdata="'debit_descendant'=${descendant_bps}b/s;${warning_bps}:;${critical_bps}:;0;"
perfdata="${perfdata} 'debit_montant'=${montant_bps}b/s"
if [[ -n "${seuil_warning_montant}" && -n "${seuil_critical_montant}" ]]; then
    warning_montant_bps=$(awk  -v v="${seuil_warning_montant}"  'BEGIN { printf "%d", v * 1000000 }')
    critical_montant_bps=$(awk -v v="${seuil_critical_montant}" 'BEGIN { printf "%d", v * 1000000 }')
    perfdata="${perfdata};${warning_montant_bps}:;${critical_montant_bps}:;0;"
else
    perfdata="${perfdata};;;0;"
fi
perfdata="${perfdata} 'latence'=${latence}ms;;;0; 'jitter'=${jitter}ms;;;0;"
perfdata="${perfdata} 'perte_paquets'=${perte}%;;;0;100 'age_mesure'=${age_secondes}s;;;0;"

resume="descendant ${descendant_mbps} Mb/s, montant ${montant_mbps} Mb/s (latence ${latence} ms, jitter ${jitter} ms) - mesure il y a ${age_heures} h"

# Mesure périmée : le cron de 04h00 n'a pas tourné (ou le test a échoué plusieurs nuits)
age_max_secondes=$(awk -v h="${age_max_heures}" 'BEGIN { printf "%d", h * 3600 }')
if [[ ${age_secondes} -gt ${age_max_secondes} ]]; then
    echo "UNKNOWN - Mesure périmée (${age_heures} h > ${age_max_heures} h) : le test de 04h00 ne tourne plus | ${perfdata}"
    exit $UNKNOWN
fi

est_inferieur() {
    awk -v valeur="$1" -v seuil="$2" 'BEGIN { exit !(valeur < seuil) }'
}

if est_inferieur "${descendant_mbps}" "${seuil_critical}"; then
    echo "CRITICAL - Débit ${resume} | ${perfdata}"
    exit $CRITICAL
fi
if [[ -n "${seuil_critical_montant}" ]] && est_inferieur "${montant_mbps}" "${seuil_critical_montant}"; then
    echo "CRITICAL - Débit ${resume} | ${perfdata}"
    exit $CRITICAL
fi
if est_inferieur "${descendant_mbps}" "${seuil_warning}"; then
    echo "WARNING - Débit ${resume} | ${perfdata}"
    exit $WARNING
fi
if [[ -n "${seuil_warning_montant}" ]] && est_inferieur "${montant_mbps}" "${seuil_warning_montant}"; then
    echo "WARNING - Débit ${resume} | ${perfdata}"
    exit $WARNING
fi

echo "OK - Débit ${resume} | ${perfdata}"
exit $OK
