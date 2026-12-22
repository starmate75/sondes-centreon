#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ipmi.sh
# Description : Interroge les capteurs IPMI d'un serveur, en local ou à distance :
#               températures, ventilateurs, alimentations, tensions et entrées
#               critiques du journal SEL
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_ipmi.sh -m <capteurs|temperature|ventilateurs|alimentations|sel>
#               [-H <hote>] [-u <utilisateur>] [-p <motdepasse>] [-f <regex>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="capteurs"
hote=""
utilisateur=""
motdepasse=""
filtre=""
seuil_warning=""
seuil_critical=""
libelle=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        capteurs      capteurs en état non nominal (défaut)
        temperature   température maximale relevée, en °C
        ventilateurs  vitesse minimale relevée, en tours/minute
        alimentations alimentations en défaut
        sel           entrées critiques du journal SEL
  -H  Hôte du contrôleur BMC (sinon accès local via le pilote noyau)
  -u  Utilisateur BMC
  -p  Mot de passe BMC
  -f  Ne considérer que les capteurs dont le nom correspond à cette regex
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Prérequis : ipmitool. En local, les droits root et le module ipmi_devintf.
AIDE
}

while getopts "m:H:u:p:f:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        H) hote="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        p) motdepasse="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v ipmitool >/dev/null 2>&1 || { echo "UNKNOWN - ipmitool introuvable"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="IPMI"

arguments=()
if [[ -n "$hote" ]]; then
    arguments=(-I lanplus -H "$hote")
    [[ -n "$utilisateur" ]] && arguments+=(-U "$utilisateur")
    [[ -n "$motdepasse"  ]] && arguments+=(-P "$motdepasse")
fi

ipmi() {
    timeout "$delai" ipmitool "${arguments[@]}" "$@" 2>&1
}

if [[ "$mode" == "sel" ]]; then
    [[ -z "$seuil_warning"  ]] && seuil_warning=1
    [[ -z "$seuil_critical" ]] && seuil_critical=5
    sortie=$(ipmi sel elist)
    code=$?
    [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
    if [[ $code -ne 0 ]]; then
        echo "CRITICAL - ${libelle} : BMC injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"
        exit $CRITICAL
    fi

    # « Deasserted » signale la fin d'un défaut
    anomalies=$(echo "$sortie" | grep -vi 'deasserted' | grep -iE 'critical|non-recoverable|failure|fault|AC lost')
    critiques=$(echo "$anomalies" | grep -c .)
    derniere=$(echo "$anomalies" | tail -1 | sed 's/ *| */ \/ /g' | cut -c1-140)
    total=$(echo "$sortie" | grep -c .)

    perfdata="'entrees_critiques'=${critiques};${seuil_warning};${seuil_critical};0 'entrees_sel'=${total};;;0"
    if [[ "$critiques" -ge "$seuil_critical" ]]; then
        echo "CRITICAL - ${libelle} : ${critiques} entrée(s) critique(s) au SEL - ${derniere} | ${perfdata}"; exit $CRITICAL
    elif [[ "$critiques" -ge "$seuil_warning" ]]; then
        echo "WARNING - ${libelle} : ${critiques} entrée(s) critique(s) au SEL - ${derniere} | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : ${total} entrée(s) au SEL, aucune critique | ${perfdata}"
    exit $OK
fi

# « full » écarterait les capteurs discrets, dont l'état des alimentations
sortie=$(ipmi sdr elist all)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if [[ $code -ne 0 ]] || [[ -z "$sortie" ]]; then
    echo "CRITICAL - ${libelle} : capteurs illisibles ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

# ipmitool sdr elist : « Nom | identifiant | état | entité | valeur »
lignes=$(echo "$sortie" | awk -F'|' -v filtre="$filtre" '
    NF >= 5 {
        nom = $1; etat = $3; valeur = $5
        gsub(/^[ \t]+|[ \t]+$/, "", nom)
        gsub(/^[ \t]+|[ \t]+$/, "", etat)
        gsub(/^[ \t]+|[ \t]+$/, "", valeur)
        if (filtre != "" && nom !~ filtre) next
        printf "%s\t%s\t%s\n", nom, etat, valeur
    }')

[[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucun capteur ne correspond"; exit $UNKNOWN; }

case "$mode" in
    capteurs)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        total=0; anormaux=0; liste=""
        while IFS=$'\t' read -r nom etat valeur; do
            [[ -z "$nom" ]] && continue
            # « ns » signale un capteur non branché, ce n'est pas une panne
            [[ "$etat" == "ns" || "$etat" == "Not Present" || -z "$etat" ]] && continue
            total=$((total + 1))
            if [[ "$etat" != "ok" ]] || [[ "${valeur,,}" =~ (failure|ac\ lost|fault|redundancy\ lost|non-redundant) ]]; then
                [[ "$etat" == "ok" ]] && etat="$valeur"
                anormaux=$((anormaux + 1)); liste+="${nom}(${etat}) "
            fi
        done <<< "$lignes"

        [[ "$total" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun capteur actif"; exit $UNKNOWN; }
        perfdata="'capteurs_anormaux'=${anormaux};${seuil_warning};${seuil_critical};0 'capteurs'=${total};;;0"
        if [[ "$anormaux" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${anormaux}/${total} capteur(s) en défaut : $(echo "$liste" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        elif [[ "$anormaux" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${anormaux}/${total} capteur(s) en défaut : $(echo "$liste" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} capteur(s), tous nominaux | ${perfdata}"
        exit $OK
        ;;

    temperature)
        [[ -z "$seuil_warning"  ]] && seuil_warning=70
        [[ -z "$seuil_critical" ]] && seuil_critical=85
        resultat=$(echo "$lignes" | awk -F'\t' '
            $3 ~ /degrees C/ {
                valeur = $3; gsub(/[^0-9.-]/, "", valeur)
                if (valeur == "") next
                n++
                if (n == 1 || valeur+0 > max+0) { max = valeur; nom = $1 }
            }
            END { printf "%d|%s|%s", n+0, max, nom }')
        IFS='|' read -r nombre maximum nom_max <<< "$resultat"
        [[ "${nombre:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun capteur de température"; exit $UNKNOWN; }

        perfdata="'temperature'=${maximum};${seuil_warning};${seuil_critical};0 'capteurs'=${nombre};;;0"
        if awk -v v="$maximum" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${maximum}°C sur ${nom_max} | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$maximum" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${maximum}°C sur ${nom_max} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${maximum}°C au plus chaud (${nom_max}), ${nombre} capteur(s) | ${perfdata}"
        exit $OK
        ;;

    ventilateurs)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1000
        [[ -z "$seuil_critical" ]] && seuil_critical=500
        resultat=$(echo "$lignes" | awk -F'\t' '
            $3 ~ /RPM/ {
                valeur = $3; gsub(/[^0-9.]/, "", valeur)
                if (valeur == "") next
                n++
                if (n == 1 || valeur+0 < min+0) { min = valeur; nom = $1 }
            }
            END { printf "%d|%s|%s", n+0, min, nom }')
        IFS='|' read -r nombre minimum nom_min <<< "$resultat"
        [[ "${nombre:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun capteur de ventilateur"; exit $UNKNOWN; }

        perfdata="'vitesse_min'=${minimum}rpm;${seuil_warning};${seuil_critical};0 'ventilateurs'=${nombre};;;0"
        # Un ventilateur qui ralentit ou s'arrête est le signal d'alerte
        if awk -v v="$minimum" -v s="$seuil_critical" 'BEGIN{ exit !(v <= s) }'; then
            echo "CRITICAL - ${libelle} : ${minimum} tr/min sur ${nom_min} | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$minimum" -v s="$seuil_warning" 'BEGIN{ exit !(v <= s) }'; then
            echo "WARNING - ${libelle} : ${minimum} tr/min sur ${nom_min} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${minimum} tr/min au plus lent (${nom_min}), ${nombre} ventilateur(s) | ${perfdata}"
        exit $OK
        ;;

    alimentations)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        total=0; en_defaut=0; liste=""
        while IFS=$'\t' read -r nom etat valeur; do
            [[ -z "$nom" ]] && continue
            echo "$nom" | grep -qiE 'ps|power supply|pwr' || continue
            [[ "$etat" == "ns" || -z "$etat" ]] && continue
            total=$((total + 1))
            # Capteur discret : l'état reste « ok » même secteur coupé, seul le texte le dit
            if [[ "$etat" != "ok" ]] || [[ "${valeur,,}" =~ (failure|ac\ lost|fault|redundancy\ lost|non-redundant) ]]; then
                en_defaut=$((en_defaut + 1)); liste+="${nom}(${valeur:-$etat}) "
            fi
        done <<< "$lignes"

        [[ "$total" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucune alimentation identifiée"; exit $UNKNOWN; }
        perfdata="'alimentations_en_defaut'=${en_defaut};${seuil_warning};${seuil_critical};0 'alimentations'=${total};;;0"

        if [[ "$en_defaut" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${en_defaut}/${total} alimentation(s) en défaut : $(echo "$liste" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        elif [[ "$en_defaut" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${en_defaut}/${total} alimentation(s) en défaut : $(echo "$liste" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} alimentation(s), toutes nominales | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (capteurs, temperature, ventilateurs, alimentations, sel)"
        exit $UNKNOWN
        ;;
esac
