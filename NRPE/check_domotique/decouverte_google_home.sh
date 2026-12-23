#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : decouverte_google_home.sh
# Description : Découvre les appareils Google Cast (enceintes, Chromecast, SHIELD)
#               du réseau et met à jour l'inventaire lu par check_google_home.sh
# Date        : 2026-07-13
# Version     : 1.0
# Usage       : decouverte_google_home.sh  (lancé par cron, 1 fois par jour)
# -----------------------------------------------------------------------------
# POURQUOI UN INVENTAIRE :
#   Les appareils sont en DHCP : leur IP peut changer. Leur MAC, non.
#   L'inventaire mémorise donc les MAC ; la sonde demande ensuite à la box
#   l'IP courante de chaque MAC (lan.getHostsList) → aucun scan à chaque check.
#
#   Le scan ne sert qu'à repérer les NOUVEAUX appareils. Les appareils déjà
#   connus sont PRÉSERVÉS (type et nom conservés), même s'ils sont éteints le
#   jour du scan (cas des SHIELD).
#
# ⚠️ Les doorbell/caméras Nest ne sont PAS découvrables (aucune API locale) :
#    elles sont déclarées manuellement dans l'inventaire avec type="doorbell",
#    et supervisées SANS le moindre paquet (lecture du dernier contact chez la box)
#    pour ne pas vider leur batterie.
#
# Types d'appareils dans l'inventaire :
#   enceinte     → toujours allumée : une absence est une anomalie
#   intermittent → SHIELD/TV, éteintes régulièrement : comptées, jamais en alerte
#   doorbell     → sur batterie : jamais interrogée directement
#
# MISE EN PLACE
#
#   Sur la machine qui exécute check_google_home.sh. Prérequis : nmap, jq, curl,
#   et une box SFR (API locale lan.getHostsList, qui donne l'IP de chaque MAC).
#   Adapter en tête de script RESEAU, et plus bas l'adresse de la box.
#
#   sudo install -o root -g root -m 755 decouverte_google_home.sh /usr/local/bin/
#
#   Un scan par nuit, en root :
#   echo '30 4 * * * root /usr/local/bin/decouverte_google_home.sh' | sudo tee /etc/cron.d/google-home
#
#   Premier scan à la main, puis lecture de l'inventaire :
#   sudo /usr/local/bin/decouverte_google_home.sh; jq . /var/lib/centreon/google_home/inventaire.json
#
#   Une sonnette n'est jamais découverte : l'ajouter dans « appareils » :
#   {"mac": "aa:bb:cc:dd:ee:ff", "nom": "Sonnette", "type": "doorbell"}
#
# =============================================================================

set -uo pipefail
IFS=$'\n\t'

readonly RESEAU="10.172.120.0/24"
readonly PORT_CAST=8008
readonly REPERTOIRE="/var/lib/centreon/google_home"
readonly INVENTAIRE="${REPERTOIRE}/inventaire.json"
readonly FICHIER_LOG="/var/log/google_home.log"
readonly VERROU="/var/lock/decouverte_google_home.lock"

# Journalise un message horodaté
journaliser() {
    printf '%s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "${FICHIER_LOG}"
}

main() {
    exec 9>"${VERROU}" || exit 1
    flock -n 9 || { journaliser "ABANDON : découverte déjà en cours"; exit 0; }

    mkdir -p "${REPERTOIRE}" || true
    [[ -f "${INVENTAIRE}" ]] || echo '{"appareils":[]}' > "${INVENTAIRE}"

    journaliser "Début du scan des appareils Google Cast (${RESEAU})"

    local ips
    ips=$(nmap -p "${PORT_CAST}" --open -T4 -n "${RESEAU}" 2>/dev/null \
          | grep -B4 "^${PORT_CAST}/tcp open" | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}')

    if [[ -z "${ips}" ]]; then
        journaliser "ERREUR : aucun appareil Cast trouvé — inventaire inchangé"
        exit 1
    fi

    local nouveaux=0
    local vus=0

    for ip in ${ips}; do
        local infos nom mac
        infos=$(curl -s -m 5 "http://${ip}:${PORT_CAST}/setup/eureka_info?options=detail" 2>/dev/null)
        printf '%s' "${infos}" | jq -e .name >/dev/null 2>&1 || continue

        nom=$(printf '%s' "${infos}" | jq -r '.name')
        mac=$(printf '%s' "${infos}" | jq -r '.mac_address // ""' | tr 'A-Z' 'a-z')

        # Les SHIELD renvoient une MAC nulle via l'API Cast : on la récupère chez la box
        if [[ -z "${mac}" || "${mac}" == "00:00:00:00:00:00" ]]; then
            mac=$(curl -s -m 5 "http://10.172.120.1/api/1.0/?method=lan.getHostsList" 2>/dev/null \
                  | grep -oE "<host [^>]*ip=\"${ip}\"[^>]*>" \
                  | grep -oE 'mac="[^"]*"' | cut -d'"' -f2 | tr 'A-Z' 'a-z' | head -1)
        fi
        [[ -z "${mac}" ]] && { journaliser "IGNORÉ : ${ip} (${nom}) — MAC introuvable"; continue; }

        vus=$(( vus + 1 ))

        # Appareil déjà connu : on ne touche à rien (le type a pu être ajusté à la main)
        if jq -e --arg m "${mac}" '.appareils[] | select(.mac == $m)' "${INVENTAIRE}" >/dev/null 2>&1; then
            continue
        fi

        # Nouvel appareil : les SHIELD / TV sont marquées « intermittent » (elles s'éteignent)
        local type="enceinte"
        if printf '%s' "${nom}" | grep -qiE 'shield|tv|chromecast'; then
            type="intermittent"
        fi

        local temporaire="${INVENTAIRE}.tmp.$$"
        jq --arg m "${mac}" --arg n "${nom}" --arg t "${type}" \
           '.appareils += [{"mac": $m, "nom": $n, "type": $t}]' "${INVENTAIRE}" > "${temporaire}" \
           && mv -f "${temporaire}" "${INVENTAIRE}"
        rm -f "${temporaire}" 2>/dev/null || true

        nouveaux=$(( nouveaux + 1 ))
        journaliser "NOUVEAU : ${nom} (${mac}) → type=${type}"
    done

    chmod 644 "${INVENTAIRE}" || true
    journaliser "Scan terminé : ${vus} appareils Cast vus, ${nouveaux} nouveau(x)"
    exit 0
}

main "$@"
