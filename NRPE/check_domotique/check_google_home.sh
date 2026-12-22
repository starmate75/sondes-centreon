#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_google_home.sh
# Description : Supervise les appareils Google Home / Cast (enceintes, SHIELD) et
#               les doorbell Nest, à partir de l'inventaire construit par
#               decouverte_google_home.sh
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_google_home.sh -m <mode> [-H <ip_box>] [-w <warn>] [-c <crit>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# -----------------------------------------------------------------------------
# ⛔ DOORBELL SUR BATTERIE — RÈGLE ABSOLUE :
#    on ne les interroge JAMAIS (ni ping, ni HTTP). Un ping réveille leur radio
#    Wi-Fi et grignote la batterie, et en veille profonde elles ne répondent pas
#    (faux DOWN garantis). On lit donc l'information CHEZ LA BOX : son champ
#    `alive` donne la date du dernier contact → impact batterie strictement nul.
#    (Même principe que les sondes Hue, qui lisent le pont et non les capteurs.)
#
# Les IP sont en DHCP : la sonde résout MAC → IP courante via la box à chaque
# check (lan.getHostsList). Aucun scan réseau ici.
#
# Types d'appareils (inventaire) :
#   enceinte     → toujours allumée : une absence est une anomalie
#   intermittent → SHIELD/TV : comptées, JAMAIS en alerte (éteintes régulièrement)
#   doorbell     → sur batterie : surveillée via la fraîcheur du dernier contact
#
#   --- Intégration Centreon (exécution locale sur le poller) ---
#   Commande Centreon :
#   $USER1$/check_google_home.sh -m $ARG1$ -w $ARG2$ -c $ARG3$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')

box="10.172.120.1"
mode=""
seuil_warning=""
seuil_critical=""
inventaire="/var/lib/centreon/google_home/inventaire.json"
delai=5

usage() {
    echo "Usage: $(basename "$0") -m <mode> [-H <ip_box>] [-w <warning>] [-c <critical>] [-f <inventaire>]"
    echo "  -m  Mode : disponibilite | maj | uptime | doorbell"
    echo "  -H  Adresse de la box (défaut: ${box})"
    echo "  -w  WARNING  — disponibilite: nb max d'absents (0) / uptime: secondes (3600) / doorbell: heures (6)"
    echo "  -c  CRITICAL — disponibilite: nb max d'absents (1) / uptime: secondes (600) / doorbell: heures (24)"
    echo "  -f  Fichier d'inventaire (défaut: ${inventaire})"
    exit $UNKNOWN
}

while getopts "m:H:w:c:f:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        H) box="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        f) inventaire="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "${mode}" ]] && { echo "UNKNOWN - Mode manquant (-m)"; exit $UNKNOWN; }
command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

if [[ ! -r "${inventaire}" ]]; then
    echo "UNKNOWN - Inventaire illisible (${inventaire}) — lancer decouverte_google_home.sh"
    exit $UNKNOWN
fi

# ── Table des équipements vue par la box (une seule requête, aucun paquet vers les appareils)
hotes_box=$(curl -s -m "${delai}" "http://${box}/api/1.0/?method=lan.getHostsList" 2>/dev/null)
[[ -z "${hotes_box}" ]] && { echo "UNKNOWN - Box injoignable (${box})"; exit $UNKNOWN; }

uptime_box=$(curl -s -m "${delai}" "http://${box}/api/1.0/?method=system.getInfo" 2>/dev/null \
             | grep -oE 'uptime="[0-9]*"' | cut -d'"' -f2)
[[ -z "${uptime_box}" ]] && uptime_box=0

# Renvoie l'IP courante d'une MAC, d'après la box
ip_de_la_mac() {
    printf '%s' "${hotes_box}" | grep -oiE "<host [^>]*mac=\"$1\"[^>]*>" \
        | grep -oE 'ip="[^"]*"' | cut -d'"' -f2 | head -1
}

# Renvoie l'ancienneté en secondes du dernier contact d'une MAC (via le champ `alive` de la box)
age_dernier_contact() {
    local vu
    vu=$(printf '%s' "${hotes_box}" | grep -oiE "<host [^>]*mac=\"$1\"[^>]*>" \
         | grep -oE 'alive="[0-9]*"' | cut -d'"' -f2 | head -1)
    [[ -z "${vu}" ]] && { echo "-1"; return; }
    local age=$(( uptime_box - vu ))
    [[ ${age} -lt 0 ]] && age=0
    echo "${age}"
}

# Interroge l'API Cast locale d'un appareil (enceintes et SHIELD uniquement, jamais les doorbell)
interroger_cast() {
    curl -s -m "${delai}" "http://$1:8008/setup/eureka_info?options=detail" 2>/dev/null
}

# Liste les appareils de l'inventaire pour un type donné : "mac|nom" par ligne
appareils_du_type() {
    jq -r --arg t "$1" '.appareils[] | select(.type == $t) | "\(.mac)|\(.nom)"' "${inventaire}" 2>/dev/null
}

case "${mode}" in

    disponibilite)
        # Les enceintes sont censées être joignables en permanence.
        # Les « intermittent » (SHIELD/TV) sont comptées mais ne déclenchent JAMAIS d'alerte.
        [[ -z "${seuil_warning}"  ]] && seuil_warning=0
        [[ -z "${seuil_critical}" ]] && seuil_critical=1

        joignables=0; absentes=0; liste_absentes=""; total=0
        while IFS='|' read -r mac nom; do
            [[ -z "${mac}" ]] && continue
            total=$(( total + 1 ))
            ip=$(ip_de_la_mac "${mac}")
            if [[ -n "${ip}" ]] && interroger_cast "${ip}" | jq -e .name >/dev/null 2>&1; then
                joignables=$(( joignables + 1 ))
            else
                absentes=$(( absentes + 1 ))
                liste_absentes="${liste_absentes}${liste_absentes:+, }${nom}"
            fi
        done < <(appareils_du_type "enceinte")

        [[ ${total} -eq 0 ]] && { echo "UNKNOWN - Aucune enceinte dans l'inventaire"; exit $UNKNOWN; }

        allumees=0; total_inter=0
        while IFS='|' read -r mac nom; do
            [[ -z "${mac}" ]] && continue
            total_inter=$(( total_inter + 1 ))
            ip=$(ip_de_la_mac "${mac}")
            if [[ -n "${ip}" ]] && interroger_cast "${ip}" | jq -e .name >/dev/null 2>&1; then
                allumees=$(( allumees + 1 ))
            fi
        done < <(appareils_du_type "intermittent")

        perfdata="'enceintes_joignables'=${joignables};;;0;${total} 'enceintes_absentes'=${absentes};${seuil_warning};${seuil_critical};0;"
        perfdata="${perfdata} 'intermittents_allumes'=${allumees};;;0;${total_inter}"
        resume="${joignables}/${total} enceintes joignables (+ ${allumees}/${total_inter} SHIELD/TV allumées)"

        if [[ ${absentes} -ge ${seuil_critical} && ${seuil_critical} -gt 0 ]]; then
            echo "CRITICAL - ${absentes} enceinte(s) injoignable(s) : ${liste_absentes} — ${resume} | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ ${absentes} -gt ${seuil_warning} ]]; then
            echo "WARNING - ${absentes} enceinte(s) injoignable(s) : ${liste_absentes} — ${resume} | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${resume} | ${perfdata}"
        exit $OK
        ;;

    maj)
        # Mises à jour de firmware en attente (champ has_update de l'API Cast)
        a_jour=0; a_mettre_a_jour=0; liste=""; injoignables=0
        while IFS='|' read -r mac nom; do
            [[ -z "${mac}" ]] && continue
            ip=$(ip_de_la_mac "${mac}")
            infos=""
            [[ -n "${ip}" ]] && infos=$(interroger_cast "${ip}")
            if ! printf '%s' "${infos}" | jq -e .name >/dev/null 2>&1; then
                injoignables=$(( injoignables + 1 ))
                continue
            fi
            if [[ "$(printf '%s' "${infos}" | jq -r '.has_update // false')" == "true" ]]; then
                a_mettre_a_jour=$(( a_mettre_a_jour + 1 ))
                liste="${liste}${liste:+, }${nom}"
            else
                a_jour=$(( a_jour + 1 ))
            fi
        done < <(appareils_du_type "enceinte"; appareils_du_type "intermittent")

        perfdata="'maj_en_attente'=${a_mettre_a_jour};;;0; 'a_jour'=${a_jour};;;0; 'injoignables'=${injoignables};;;0;"

        [[ $(( a_jour + a_mettre_a_jour )) -eq 0 ]] && { echo "UNKNOWN - Aucun appareil joignable (${injoignables} dans l'inventaire)"; exit $UNKNOWN; }
        if [[ ${a_mettre_a_jour} -gt 0 ]]; then
            echo "WARNING - ${a_mettre_a_jour} appareil(s) avec une mise à jour en attente : ${liste} (${a_jour} à jour) | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - Tous les appareils joignables sont à jour (${a_jour}) | ${perfdata}"
        exit $OK
        ;;

    uptime)
        # Alerte si un appareil a redémarré récemment (uptime INFÉRIEUR au seuil)
        [[ -z "${seuil_warning}"  ]] && seuil_warning=3600
        [[ -z "${seuil_critical}" ]] && seuil_critical=600

        redemarres_warn=0; redemarres_crit=0; liste=""; controles=0
        while IFS='|' read -r mac nom; do
            [[ -z "${mac}" ]] && continue
            ip=$(ip_de_la_mac "${mac}")
            infos=""
            [[ -n "${ip}" ]] && infos=$(interroger_cast "${ip}")
            printf '%s' "${infos}" | jq -e .name >/dev/null 2>&1 || continue
            controles=$(( controles + 1 ))
            uptime=$(printf '%s' "${infos}" | jq -r '.uptime // 0 | floor')
            if [[ "${uptime}" -lt "${seuil_critical}" ]]; then
                redemarres_crit=$(( redemarres_crit + 1 ))
                liste="${liste}${liste:+, }${nom} ($(( uptime / 60 )) min)"
            elif [[ "${uptime}" -lt "${seuil_warning}" ]]; then
                redemarres_warn=$(( redemarres_warn + 1 ))
                liste="${liste}${liste:+, }${nom} ($(( uptime / 60 )) min)"
            fi
        done < <(appareils_du_type "enceinte")

        perfdata="'redemarrages_recents'=$(( redemarres_warn + redemarres_crit ));;;0; 'controles'=${controles};;;0;"

        [[ ${controles} -eq 0 ]] && { echo "UNKNOWN - Aucune enceinte joignable"; exit $UNKNOWN; }
        if [[ ${redemarres_crit} -gt 0 ]]; then
            echo "CRITICAL - Redémarrage très récent : ${liste} | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ ${redemarres_warn} -gt 0 ]]; then
            echo "WARNING - Redémarrage récent : ${liste} | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - Aucun redémarrage récent (${controles} enceintes contrôlées) | ${perfdata}"
        exit $OK
        ;;

    doorbell)
        # ⛔ AUCUN paquet n'est envoyé vers les doorbell : on lit le dernier contact chez la box.
        # Seuils en HEURES : une doorbell muette depuis longtemps = batterie morte ou Wi-Fi perdu.
        [[ -z "${seuil_warning}"  ]] && seuil_warning=6
        [[ -z "${seuil_critical}" ]] && seuil_critical=24

        [[ ${uptime_box} -eq 0 ]] && { echo "UNKNOWN - Uptime de la box illisible (${box}) : ancienneté des contacts incalculable"; exit $UNKNOWN; }
        warn_s=$(( seuil_warning  * 3600 ))
        crit_s=$(( seuil_critical * 3600 ))

        total=0; muettes_warn=0; muettes_crit=0; resume=""; liste_alerte=""; perfdata=""
        while IFS='|' read -r mac nom; do
            [[ -z "${mac}" ]] && continue
            total=$(( total + 1 ))
            age=$(age_dernier_contact "${mac}")

            if [[ "${age}" -lt 0 ]]; then
                muettes_crit=$(( muettes_crit + 1 ))
                liste_alerte="${liste_alerte}${liste_alerte:+, }${nom} (inconnue de la box)"
                continue
            fi

            heures=$(awk -v s="${age}" 'BEGIN { printf "%.1f", s / 3600 }')
            etiquette=$(printf '%s' "${nom}" | tr ' ' '_' | tr 'A-Z' 'a-z')
            perfdata="${perfdata}'contact_${etiquette}'=${age}s;${warn_s};${crit_s};0; "
            resume="${resume}${resume:+, }${nom} (${heures} h)"

            if [[ "${age}" -ge "${crit_s}" ]]; then
                muettes_crit=$(( muettes_crit + 1 ))
                liste_alerte="${liste_alerte}${liste_alerte:+, }${nom} (${heures} h)"
            elif [[ "${age}" -ge "${warn_s}" ]]; then
                muettes_warn=$(( muettes_warn + 1 ))
                liste_alerte="${liste_alerte}${liste_alerte:+, }${nom} (${heures} h)"
            fi
        done < <(appareils_du_type "doorbell")

        [[ ${total} -eq 0 ]] && { echo "UNKNOWN - Aucune doorbell dans l'inventaire"; exit $UNKNOWN; }

        if [[ ${muettes_crit} -gt 0 ]]; then
            echo "CRITICAL - Doorbell sans signe de vie : ${liste_alerte} (seuil ${seuil_critical} h) | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ ${muettes_warn} -gt 0 ]]; then
            echo "WARNING - Doorbell silencieuse : ${liste_alerte} (seuil ${seuil_warning} h) | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${total} doorbell vues récemment par la box : ${resume} | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (disponibilite | maj | uptime | doorbell)"
        exit $UNKNOWN
        ;;
esac
