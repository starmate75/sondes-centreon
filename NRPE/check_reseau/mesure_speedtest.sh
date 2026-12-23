#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : mesure_speedtest.sh
# Description : Lance UN test de débit Ookla et stocke le résultat dans un cache
#               JSON, lu ensuite par la sonde check_speedtest_cache.sh.
# Date        : 2026-07-13
# Version     : 1.1
# Usage       : mesure_speedtest.sh  (lancé par cron à 04h00, jamais en check actif)
# -----------------------------------------------------------------------------
# POURQUOI CE DÉCOUPLAGE :
#   Un speedtest SATURE volontairement la ligne (~40 s à 100 % en download puis
#   en upload). Exécuté en check actif Centreon (toutes les 5 min), il provoque
#   du bufferbloat : latence de plusieurs secondes, pertes de paquets, timeouts
#   en cascade sur les autres sondes... et tout le réseau domestique décroche.
#   ➜ La mesure est donc faite UNE fois par nuit par ce script (cron 04h00),
#     et la sonde Centreon se contente de LIRE le cache (aucun trafic réseau).
#
# MISE EN PLACE
#
#   Sur la machine qui exécute check_speedtest_cache.sh. Prérequis : jq et le
#   client officiel « speedtest » d'Ookla dans /usr/local/bin/.
#
#   sudo install -o root -g root -m 755 mesure_speedtest.sh /usr/local/bin/
#
#   Une mesure par nuit, en root :
#   echo '0 4 * * * root /usr/local/bin/mesure_speedtest.sh' | sudo tee /etc/cron.d/speedtest
#
#   Première mesure à la main, puis lecture du journal :
#   sudo /usr/local/bin/mesure_speedtest.sh; tail -3 /var/log/speedtest.log
#
# =============================================================================

set -uo pipefail
IFS=$'\n\t'

readonly BINAIRE_SPEEDTEST="/usr/local/bin/speedtest"
readonly REPERTOIRE_CACHE="/var/lib/centreon/speedtest"
readonly FICHIER_CACHE="${REPERTOIRE_CACHE}/resultat.json"
readonly FICHIER_LOG="/var/log/speedtest.log"
readonly VERROU="/var/lock/mesure_speedtest.lock"
readonly DELAI_MAX=180

# Journalise un message horodaté dans le fichier de log
journaliser() {
    local message="$1"
    printf '%s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${message}" >> "${FICHIER_LOG}"
}

main() {
    # Verrou : jamais deux speedtests simultanés (ils se satureraient l'un l'autre)
    exec 9>"${VERROU}" || { journaliser "ERREUR : impossible d'ouvrir le verrou ${VERROU}"; exit 1; }
    if ! flock -n 9; then
        journaliser "ABANDON : un test est déjà en cours (verrou ${VERROU})"
        exit 0
    fi

    if [[ ! -x "${BINAIRE_SPEEDTEST}" ]]; then
        journaliser "ERREUR : binaire introuvable (${BINAIRE_SPEEDTEST})"
        exit 1
    fi

    mkdir -p "${REPERTOIRE_CACHE}" || true

    journaliser "Début du test de débit"

    local resultat
    resultat=$(timeout "${DELAI_MAX}" "${BINAIRE_SPEEDTEST}" \
        --format=json --accept-license --accept-gdpr --progress=no 2>>"${FICHIER_LOG}")
    local code_retour=$?

    if [[ ${code_retour} -ne 0 ]]; then
        journaliser "ERREUR : speedtest a échoué (code ${code_retour}) — cache non modifié"
        exit 1
    fi

    # On ne remplace le cache que si le JSON est valide et contient bien les débits
    if ! printf '%s' "${resultat}" | jq -e '.download.bandwidth and .upload.bandwidth' >/dev/null 2>&1; then
        journaliser "ERREUR : réponse JSON invalide ou incomplète — cache non modifié"
        exit 1
    fi

    # Écriture atomique : la sonde ne doit jamais lire un fichier à moitié écrit
    local fichier_temporaire="${FICHIER_CACHE}.tmp.$$"
    printf '%s\n' "${resultat}" > "${fichier_temporaire}" || {
        journaliser "ERREUR : écriture du cache impossible"
        rm -f "${fichier_temporaire}" || true
        exit 1
    }
    chmod 644 "${fichier_temporaire}" || true
    mv -f "${fichier_temporaire}" "${FICHIER_CACHE}" || {
        journaliser "ERREUR : remplacement du cache impossible"
        rm -f "${fichier_temporaire}" || true
        exit 1
    }

    # Les débits Ookla sont en OCTETS/s : ×8 pour obtenir des bits/s
    local descendant montant
    descendant=$(printf '%s' "${resultat}" | jq -r '(.download.bandwidth * 8 / 1000000) | floor')
    montant=$(printf '%s' "${resultat}" | jq -r '(.upload.bandwidth * 8 / 1000000) | floor')
    journaliser "OK : descendant ${descendant} Mb/s, montant ${montant} Mb/s — cache mis à jour"

    exit 0
}

main "$@"
