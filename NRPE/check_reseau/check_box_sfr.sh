#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_box_sfr.sh
# Description : Supervise une box SFR NB6VAC (fibre FTTH) via son API locale XML.
#               Modes : connexion (WAN + fibre), temperature, uptime.
# Date        : 2026-11-16
# Version     : 1.4
# MODIF       : 2026-07-13 - Suppression de l'uptime WAN du message « connexion » (redondant avec
#               le mode uptime) et de la tension d'alimentation du mode « temperature » (inutile)
# MODIF       : 2026-07-13 - Ajout du mode « equipements » (appareils vus par la box, filaire/Wi-Fi)
# MODIF       : 2026-11-16 - Mode « uptime » : firmware dans toutes les sorties et détection d'un
#               changement de version au redémarrage (état dans /var/lib/centreon-engine)
# Usage       : ./check_box_sfr.sh -H <ip_box> -m <mode> [-w <warning>] [-c <critical>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# -----------------------------------------------------------------------------
# API : http://<ip_box>/api/1.0/?method=<methode>   (XML, sans authentification)
#   wan.getInfo    → status, uptime, ip_addr, infra
#   ftth.getInfo   → status de la fibre
#   system.getInfo → uptime, temperature (millidegrés), alimvoltage (mV), firmware
#
# ⚠️ La box SFR NB6VAC N'EXPOSE PAS de SNMP, et son API ne fournit AUCUN compteur
#    de trafic : il est impossible d'en tirer une courbe de débit consommé.
#    Pour le débit atteignable, voir check_speedtest_cache.sh (mesure nocturne).
#
#   --- Intégration Centreon (exécution locale sur le poller) ---
#   Commande Centreon :
#   $USER1$/check_box_sfr.sh -H $HOSTADDRESS$ -m $_SERVICEMODE$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')

hote=""
mode=""
seuil_warning=""
seuil_critical=""
delai=8

usage() {
    echo "Usage: $(basename "$0") -H <ip_box> -m <mode> [-w <warning>] [-c <critical>] [-t <timeout>]"
    echo "  -H  Adresse IP de la box (obligatoire)"
    echo "  -m  Mode : connexion | temperature | uptime | equipements (obligatoire)"
    echo "  -w  Seuil WARNING  — temperature: °C (70) / uptime: secondes (86400) / equipements: nombre mini (20)"
    echo "  -c  Seuil CRITICAL — temperature: °C (80) / uptime: secondes (7200) / equipements: nombre mini (10)"
    echo "  -t  Timeout HTTP en secondes (défaut: ${delai})"
    exit $UNKNOWN
}

while getopts "H:m:w:c:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "${hote}" ]] && { echo "UNKNOWN - Adresse de la box manquante (-H)"; exit $UNKNOWN; }
[[ -z "${mode}" ]] && { echo "UNKNOWN - Mode manquant (-m)";               exit $UNKNOWN; }

# Interroge une méthode de l'API et renvoie le XML
interroger_api() {
    local methode="$1"
    curl -s -m "${delai}" "http://${hote}/api/1.0/?method=${methode}" 2>/dev/null
}

# Extrait la valeur d'un attribut XML : extraire_attribut "<xml>" "nom_attribut"
extraire_attribut() {
    local xml="$1"
    local attribut="$2"
    printf '%s' "${xml}" | grep -oE "${attribut}=\"[^\"]*\"" | head -1 | cut -d'"' -f2
}

# Convertit des secondes en jours/heures/minutes lisibles
formater_duree() {
    local secondes="$1"
    printf '%dj %dh %dm' $(( secondes / 86400 )) $(( (secondes % 86400) / 3600 )) $(( (secondes % 3600) / 60 ))
}

case "${mode}" in

    connexion)
        xml_wan=$(interroger_api "wan.getInfo")
        [[ -z "${xml_wan}" ]] && { echo "UNKNOWN - Box injoignable (${hote})"; exit $UNKNOWN; }

        statut_wan=$(extraire_attribut "${xml_wan}" "status")
        [[ -z "${statut_wan}" ]] && { echo "UNKNOWN - Réponse API invalide (wan.getInfo)"; exit $UNKNOWN; }

        uptime_wan=$(extraire_attribut "${xml_wan}" "uptime")
        ip_publique=$(extraire_attribut "${xml_wan}" "ip_addr")
        infra=$(extraire_attribut "${xml_wan}" "infra")

        xml_ftth=$(interroger_api "ftth.getInfo")
        statut_ftth=$(printf '%s' "${xml_ftth}" | grep -oE '<ftth status="[^"]*"' | cut -d'"' -f2)
        [[ -z "${statut_ftth}" ]] && statut_ftth="inconnu"

        [[ -z "${uptime_wan}" ]] && uptime_wan=0

        code_wan=0;  [[ "${statut_wan}"  == "up" ]] && code_wan=1
        code_ftth=0; [[ "${statut_ftth}" == "up" ]] && code_ftth=1
        # uptime_wan reste en perfdata (une chute révèle une reconnexion WAN) mais n'est plus
        # affiché : l'information ferait doublon avec le mode uptime
        perfdata="'wan_actif'=${code_wan};;;0;1 'fibre_active'=${code_ftth};;;0;1 'uptime_wan'=${uptime_wan}s;;;0;"

        if [[ "${statut_wan}" != "up" || "${statut_ftth}" != "up" ]]; then
            echo "CRITICAL - Connexion Internet coupée : WAN ${statut_wan}, fibre ${statut_ftth} | ${perfdata}"
            exit $CRITICAL
        fi

        echo "OK - Connexion Internet active (${infra}) : IP ${ip_publique}, fibre ${statut_ftth} | ${perfdata}"
        exit $OK
        ;;

    temperature)
        [[ -z "${seuil_warning}"  ]] && seuil_warning=70
        [[ -z "${seuil_critical}" ]] && seuil_critical=80

        xml=$(interroger_api "system.getInfo")
        [[ -z "${xml}" ]] && { echo "UNKNOWN - Box injoignable (${hote})"; exit $UNKNOWN; }

        # La box renvoie des millidegrés (ex: 61844 = 61,8 °C)
        brut=$(extraire_attribut "${xml}" "temperature")
        [[ -z "${brut}" ]] && { echo "UNKNOWN - Température absente de la réponse API"; exit $UNKNOWN; }
        temperature=$(awk -v v="${brut}" 'BEGIN { printf "%.1f", v / 1000 }')

        perfdata="'temperature'=${temperature}C;${seuil_warning};${seuil_critical};0;"

        if awk -v t="${temperature}" -v s="${seuil_critical}" 'BEGIN { exit !(t >= s) }'; then
            echo "CRITICAL - Box en surchauffe : ${temperature} °C (seuil ${seuil_critical} °C) | ${perfdata}"
            exit $CRITICAL
        fi
        if awk -v t="${temperature}" -v s="${seuil_warning}" 'BEGIN { exit !(t >= s) }'; then
            echo "WARNING - Température de la box élevée : ${temperature} °C (seuil ${seuil_warning} °C) | ${perfdata}"
            exit $WARNING
        fi

        echo "OK - Température de la box : ${temperature} °C | ${perfdata}"
        exit $OK
        ;;

    uptime)
        # Alerte si l'uptime est INFÉRIEUR au seuil : détecte un redémarrage de la box
        [[ -z "${seuil_warning}"  ]] && seuil_warning=86400
        [[ -z "${seuil_critical}" ]] && seuil_critical=7200

        xml=$(interroger_api "system.getInfo")
        [[ -z "${xml}" ]] && { echo "UNKNOWN - Box injoignable (${hote})"; exit $UNKNOWN; }

        uptime=$(extraire_attribut "${xml}" "uptime")
        [[ -z "${uptime}" ]] && { echo "UNKNOWN - Uptime absent de la réponse API"; exit $UNKNOWN; }

        firmware=$(extraire_attribut "${xml}" "version_mainfirmware")
        [[ -z "${firmware}" ]] && firmware="inconnu"
        duree=$(formater_duree "${uptime}")
        perfdata="'uptime'=${uptime}s;${seuil_warning}:;${seuil_critical}:;0;"

        # Dernier firmware vu, mémorisé entre deux contrôles : SFR met à jour la box
        # à distance la nuit, et seul un changement de version distingue cette mise à
        # jour d'un plantage. Centreon n'archive la sortie qu'aux changements d'état.
        fichier_etat="${FICHIER_ETAT_BOX:-/var/lib/centreon-engine/box_sfr_${hote}.etat}"
        maintenant=$(date +%s)
        demarrage=$(( maintenant - uptime ))
        fw_memorise=""; fw_precedent=""; vu_depuis=""; change_le=""
        if [[ -r "${fichier_etat}" ]]; then
            while IFS='=' read -r cle valeur; do
                case "${cle}" in
                    firmware)  fw_memorise="${valeur}" ;;
                    precedent) fw_precedent="${valeur}" ;;
                    vu_depuis) vu_depuis="${valeur}" ;;
                    change_le) change_le="${valeur}" ;;
                esac
            done < "${fichier_etat}"
        fi
        if [[ -z "${fw_memorise}" ]]; then
            vu_depuis="${maintenant}"
        elif [[ "${fw_memorise}" != "${firmware}" ]]; then
            fw_precedent="${fw_memorise}"; change_le="${maintenant}"; vu_depuis="${maintenant}"
        fi
        printf 'firmware=%s\nprecedent=%s\nvu_depuis=%s\nchange_le=%s\n' \
            "${firmware}" "${fw_precedent}" "${vu_depuis}" "${change_le}" > "${fichier_etat}.tmp" 2>/dev/null \
            && mv -f "${fichier_etat}.tmp" "${fichier_etat}" 2>/dev/null || true

        if [[ -n "${change_le}" && "${change_le}" -ge "${demarrage}" ]]; then
            info_fw="firmware MIS À JOUR : ${fw_precedent} → ${firmware}"
        elif [[ -n "${fw_memorise}" && "${vu_depuis}" -lt "${demarrage}" ]]; then
            info_fw="firmware inchangé ${firmware}"
        else
            info_fw="firmware ${firmware}, pas d'historique avant ce démarrage"
        fi

        if [[ "${uptime}" -lt "${seuil_critical}" ]]; then
            echo "CRITICAL - La box vient de redémarrer : uptime ${duree} (${info_fw}) | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ "${uptime}" -lt "${seuil_warning}" ]]; then
            echo "WARNING - Redémarrage récent de la box : uptime ${duree} (${info_fw}) | ${perfdata}"
            exit $WARNING
        fi

        echo "OK - Box en ligne depuis ${duree} (firmware ${firmware}) | ${perfdata}"
        exit $OK
        ;;

    equipements)
        # Alerte si le nombre d'appareils en ligne CHUTE (panne Wi-Fi, switch mort).
        # Volontairement pas de seuil haut : le nombre varie sans arrêt (téléphones, objets
        # connectés qui se réveillent) — un seuil haut ne produirait que des faux positifs.
        [[ -z "${seuil_warning}"  ]] && seuil_warning=20
        [[ -z "${seuil_critical}" ]] && seuil_critical=10

        xml=$(interroger_api "lan.getHostsList")
        [[ -z "${xml}" ]] && { echo "UNKNOWN - Box injoignable (${hote})"; exit $UNKNOWN; }

        lignes_hotes=$(printf '%s' "${xml}" | grep -oE '<host [^>]*>')
        [[ -z "${lignes_hotes}" ]] && { echo "UNKNOWN - Aucun équipement dans la réponse API"; exit $UNKNOWN; }

        connus=$(printf '%s\n' "${lignes_hotes}" | grep -c '<host ')
        lignes_en_ligne=$(printf '%s\n' "${lignes_hotes}" | grep 'status="online"')
        en_ligne=$(printf '%s\n' "${lignes_en_ligne}" | grep -c '<host ' )
        [[ -z "${lignes_en_ligne}" ]] && en_ligne=0
        hors_ligne=$(( connus - en_ligne ))

        # iface : lan* = filaire, wl* = Wi-Fi
        filaire=$(printf '%s\n' "${lignes_en_ligne}" | grep -cE 'iface="lan[0-9]*"')
        wifi=$(printf '%s\n'    "${lignes_en_ligne}" | grep -cE 'iface="wl[0-9]*"')

        perfdata="'equipements_en_ligne'=${en_ligne};${seuil_warning}:;${seuil_critical}:;0;"
        perfdata="${perfdata} 'filaire'=${filaire};;;0; 'wifi'=${wifi};;;0; 'hors_ligne'=${hors_ligne};;;0;"

        resume="${en_ligne} équipements en ligne (${filaire} filaire, ${wifi} Wi-Fi) sur ${connus} connus"

        if [[ "${en_ligne}" -lt "${seuil_critical}" ]]; then
            echo "CRITICAL - Effondrement du réseau : ${resume} | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ "${en_ligne}" -lt "${seuil_warning}" ]]; then
            echo "WARNING - Peu d'équipements connectés : ${resume} | ${perfdata}"
            exit $WARNING
        fi

        echo "OK - ${resume} | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (connexion | temperature | uptime | equipements)"
        exit $UNKNOWN
        ;;
esac
