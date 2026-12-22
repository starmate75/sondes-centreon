#!/usr/bin/env bash
# =============================================================================
# NOM         : check_temperature.sh
# DESCRIPTION : Vérifie la température des composants système via lm-sensors
#               ou /sys/class/thermal si sensors n'est pas disponible.
#               Le nom de chaque sonde inclut le chip parent (ex: coretemp_Core_0)
#               pour un résultat lisible et non ambigu.
# USAGE       : check_temperature.sh [-w <warn>] [-c <crit>] [-t <timeout>] [-s <filtre>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.5
# DATE        : 2026-12-22
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de toutes les sondes de température :
#   ./check_temperature.sh
#
#   Avec seuils et filtre sur les sondes CPU :
#   ./check_temperature.sh -w 65 -c 80 -s "coretemp"
#
#   Filtrer les sondes NVMe uniquement :
#   ./check_temperature.sh -w 50 -c 65 -s "nvme"
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_temperature.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_temperature]=/usr/lib/nagios/plugins/check_temperature.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_temperature -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_temperature : /usr/lib/nagios/plugins/check_temperature.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_temperature!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# --- Codes retour Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
WARN=70
CRIT=85
TIMEOUT=15
FILTRE=""

# --- Affichage de l'aide ---
usage() {
    echo "Usage: $(basename "$0") [-w <warn_temp>] [-c <crit_temp>] [-t <timeout>] [-s <filtre_nom>]"
    echo "  -w  Seuil warning en °C   (défaut: ${WARN})"
    echo "  -c  Seuil critical en °C  (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes   (défaut: ${TIMEOUT})"
    echo "  -s  Filtre partiel sur le nom chip_label (insensible à la casse)"
    exit "${UNKNOWN}"
}

# --- Parsing des options ---
while getopts "w:c:t:s:h" opt; do
    case "${opt}" in
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        s) FILTRE="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

# --- Table de correspondance : noms techniques → noms lisibles ---
mapper_nom_sonde() {
    local nom="$1"
    # RAM DDR (jc42_ddr0, jc42_ddr1 …)
    if [[ "${nom}" =~ ^jc42_ddr([0-9]+)$ ]];          then echo "RAM_DDR${BASH_REMATCH[1]}"; return; fi
    # Carte mère
    [[ "${nom}" == "acpitz_temp1" ]]                   && { echo "Carte_mere"; return; }
    # CPU Package
    [[ "${nom}" =~ ^coretemp_Package ]]                && { echo "CPU_Package"; return; }
    # CPU Core X
    if [[ "${nom}" =~ ^coretemp_Core_([0-9]+)$ ]];     then echo "CPU_Core_${BASH_REMATCH[1]}"; return; fi
    # Carte réseau PHY
    [[ "${nom}" =~ _PHY_Temperature$ ]]                && { echo "Carte_reseau_PHY"; return; }
    # Carte réseau MAC
    [[ "${nom}" =~ _MAC_Temperature$ ]]                && { echo "Carte_reseau_MAC"; return; }
    echo "${nom}"
}

# --- Tableaux pour stocker les résultats ---
declare -a noms_sondes=()
declare -a valeurs_temps=()

# --- Méthode 1 : sensors (lm-sensors) ---
if command -v sensors &>/dev/null; then

    # Tentative avec sensors -j + jq (JSON structuré avec contexte chip)
    if command -v jq &>/dev/null; then
        sensors_json=$(LC_ALL=C.UTF-8 timeout "${TIMEOUT}" sensors -j 2>/dev/null)
        json_rc=$?

        if [[ "${json_rc}" -eq 0 && -n "${sensors_json}" ]]; then
            # Compteur par chip_short pour différencier les doublons (ex: 4x jc42)
            declare -A compteurs_chip=()

            while IFS='|' read -r chip_short label valeur_raw; do
                [[ -z "${chip_short}" || -z "${label}" || -z "${valeur_raw}" ]] && continue
                valeur=$(LC_NUMERIC=C printf "%.0f" "${valeur_raw}" 2>/dev/null) || continue

                # Incrémenter le compteur pour ce chip_short
                compteurs_chip["${chip_short}"]=$(( ${compteurs_chip["${chip_short}"]:-0} + 1 ))
                idx_chip="${compteurs_chip["${chip_short}"]}"

                # Nommage lisible selon le type de chip
                case "${chip_short}" in
                    jc42)
                        # Sondes RAM DDR : jc42_ddr0, jc42_ddr1...
                        nom_chip="jc42_ddr$(( idx_chip - 1 ))"
                        nom_complet="${nom_chip}"
                        ;;
                    coretemp)
                        # CPU cores : coretemp_Core_0, coretemp_Package...
                        nom_complet="coretemp_${label}"
                        ;;
                    acpitz)
                        nom_complet="acpitz_${label}"
                        ;;
                    *)
                        nom_complet="${chip_short}_${label}"
                        ;;
                esac

                if [[ -n "${FILTRE}" ]] && ! echo "${nom_complet}" | grep -qi "${FILTRE}"; then
                    continue
                fi
                nom_complet=$(mapper_nom_sonde "${nom_complet}")
                noms_sondes+=("${nom_complet}")
                valeurs_temps+=("${valeur}")
            done < <(echo "${sensors_json}" | jq -r '
                to_entries[] |
                .key as $chip_full |
                ($chip_full | split("-")[0]) as $chip_short |
                .value |
                to_entries[] |
                select(.key != "Adapter") |
                .key as $label |
                .value |
                to_entries[] |
                select(.key | endswith("_input")) |
                select(.value != null and .value > -50 and .value < 200) |
                [$chip_short, ($label | gsub(" "; "_")), (.value | tostring)] |
                join("|")
            ' 2>/dev/null)
        fi
    fi

    # Fallback texte : parsing sensors avec contexte chip
    if [[ "${#noms_sondes[@]}" -eq 0 ]]; then
        sensors_text=$(LC_ALL=C.UTF-8 timeout "${TIMEOUT}" sensors 2>/dev/null)
        if [[ $? -eq 0 && -n "${sensors_text}" ]]; then
            chip_courant=""
            while IFS= read -r ligne; do
                # Ligne de chip : commence par une lettre, pas de ':'
                if [[ "${ligne}" =~ ^[a-zA-Z] ]] && [[ ! "${ligne}" =~ ":" ]]; then
                    chip_courant="${ligne%%-*}"
                # Ligne de valeur : contient '°C'
                elif [[ "${ligne}" =~ °C ]]; then
                    label=$(echo "${ligne}" | cut -d: -f1 | xargs)
                    valeur_raw=$(echo "${ligne}" | grep -oE '[+-][0-9]+\.[0-9]+' | head -1)
                    [[ -z "${valeur_raw}" || -z "${label}" ]] && continue
                    valeur=$(LC_NUMERIC=C printf "%.0f" "${valeur_raw}" 2>/dev/null) || continue
                    nom_complet="${chip_courant}_${label// /_}"

                    if [[ -n "${FILTRE}" ]] && ! echo "${nom_complet}" | grep -qi "${FILTRE}"; then
                        continue
                    fi
                    nom_complet=$(mapper_nom_sonde "${nom_complet}")
                    noms_sondes+=("${nom_complet}")
                    valeurs_temps+=("${valeur}")
                fi
            done <<< "${sensors_text}"
        fi
    fi
fi

# --- Méthode 2 : /sys/class/thermal (si sensors ne donne rien) ---
if [[ "${#noms_sondes[@]}" -eq 0 ]]; then
    if [[ -d /sys/class/thermal ]]; then
        idx=0
        for zone_dir in /sys/class/thermal/thermal_zone*/; do
            [[ -f "${zone_dir}temp" ]] || continue

            temp_raw=$(cat "${zone_dir}temp" 2>/dev/null)
            if [[ -z "${temp_raw}" || ! "${temp_raw}" =~ ^[0-9]+$ ]]; then
                continue
            fi

            valeur=$(awk -v t="${temp_raw}" 'BEGIN { printf "%d", t/1000 }')

            zone_type="thermal_zone${idx}"
            if [[ -f "${zone_dir}type" ]]; then
                zone_type=$(cat "${zone_dir}type" 2>/dev/null | tr ' ' '_')
            fi

            nom="thermal_${zone_type}"

            if [[ -n "${FILTRE}" ]] && ! echo "${nom}" | grep -qi "${FILTRE}"; then
                idx=$(( idx + 1 ))
                continue
            fi

            nom=$(mapper_nom_sonde "${nom}")
            noms_sondes+=("${nom}")
            valeurs_temps+=("${valeur}")
            idx=$(( idx + 1 ))
        done
    fi
fi

# --- Vérification qu'au moins une sonde a été trouvée ---
if [[ "${#noms_sondes[@]}" -eq 0 ]]; then
    if [[ -n "${FILTRE}" ]]; then
        echo "UNKNOWN - Aucune sonde thermique correspondant au filtre '${FILTRE}' détectée"
    else
        echo "UNKNOWN - Aucune sonde thermique détectée (lm-sensors non installé et /sys/class/thermal vide)"
    fi
    exit "${UNKNOWN}"
fi

# --- Évaluation des seuils ---
statut="${OK}"
msg_critique=""
msg_warning=""
msg_ok=""
perfdata=""

for i in "${!noms_sondes[@]}"; do
    nom="${noms_sondes[$i]}"
    valeur="${valeurs_temps[$i]}"

    # Label propre pour perfdata
    label=$(echo "${nom}" | sed 's/[^a-zA-Z0-9_]/_/g')

    perfdata="${perfdata} '${label}'=${valeur};${WARN};${CRIT}"

    if [[ "${valeur}" -ge "${CRIT}" ]]; then
        msg_critique="${msg_critique} ${nom}=${valeur}°C"
        [[ "${statut}" -lt "${CRITICAL}" ]] && statut="${CRITICAL}"
    elif [[ "${valeur}" -ge "${WARN}" ]]; then
        msg_warning="${msg_warning} ${nom}=${valeur}°C"
        [[ "${statut}" -lt "${WARNING}" ]] && statut="${WARNING}"
    else
        msg_ok="${msg_ok} ${nom}=${valeur}°C"
    fi
done

# --- Construction du message final ---
nb_sondes="${#noms_sondes[@]}"

case "${statut}" in
    "${CRITICAL}")
        message="CRITICAL - Températures critiques :${msg_critique}"
        [[ -n "${msg_warning}" ]] && message="${message} / Warning :${msg_warning}"
        [[ -n "${msg_ok}" ]]      && message="${message} / OK :${msg_ok}"
        ;;
    "${WARNING}")
        message="WARNING - Températures en warning :${msg_warning}"
        [[ -n "${msg_ok}" ]]      && message="${message} / OK :${msg_ok}"
        ;;
    *)
        message="OK - ${nb_sondes} sonde(s) :${msg_ok}"
        ;;
esac

echo "${message} |${perfdata}"
exit "${statut}"
