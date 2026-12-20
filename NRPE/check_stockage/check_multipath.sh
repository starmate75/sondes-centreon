#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_multipath.sh
# Description : Détecte les chemins multipath dégradés vers le SAN : chemins
#               failed ou faulty, groupes actifs et périphériques ne disposant
#               plus que d'un seul chemin
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_multipath.sh [-m <chemins|redondance>] [-f <regex>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="chemins"
filtre=""
seuil_warning=1
seuil_critical=2
libelle="Multipath"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        chemins    chemins en défaut (failed, faulty, offline) — défaut
        redondance périphériques n'ayant plus qu'un seul chemin actif
  -f  Ne considérer que les périphériques dont le nom correspond à cette regex
  -w  Seuil warning (défaut 1)
  -c  Seuil critical (défaut 2)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Nécessite les droits root (multipath -ll).
AIDE
}

while getopts "m:f:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v multipath >/dev/null 2>&1 || { echo "UNKNOWN - multipath introuvable (paquet multipath-tools)"; exit $UNKNOWN; }

sortie=$(timeout "$delai" multipath -ll 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if echo "$sortie" | grep -qiE 'permission denied|must be run as root'; then
    echo "UNKNOWN - ${libelle} : droits root nécessaires"
    exit $UNKNOWN
fi
if [[ -z "$sortie" ]]; then
    echo "UNKNOWN - ${libelle} : aucun périphérique multipath configuré"
    exit $UNKNOWN
fi

# multipath -ll : une ligne d'en-tête par périphérique, puis les chemins indentés
resume=$(awk -v filtre="$filtre" '
    # Seule la ligne d en-tete d un peripherique porte son device mapper (dm-N) :
    # les lignes « size=... features=... » commencent aussi en colonne 0
    / dm-[0-9]+/ {
        nom = $1
        garde = (filtre == "" || nom ~ filtre)
        if (garde) { peripheriques++ }
        courant = garde ? nom : ""
        next
    }
    courant != "" && /[0-9]+:[0-9]+:[0-9]+:[0-9]+/ {
        total_chemins++
        actifs_du_peripherique[courant]++
        if ($0 ~ /failed|faulty|offline|shaky/) {
            defaillants++
            actifs_du_peripherique[courant]--
            liste_defaillants = liste_defaillants courant " "
        }
    }
    END {
        seuls = 0
        for (p in actifs_du_peripherique) {
            if (actifs_du_peripherique[p] <= 1) { seuls++; liste_seuls = liste_seuls p " " }
        }
        printf "%d|%d|%d|%d|%s|%s", peripheriques+0, total_chemins+0, defaillants+0, seuls+0, liste_defaillants, liste_seuls
    }
' <<< "$sortie")

IFS='|' read -r peripheriques chemins defaillants seuls noms_defaillants noms_seuls <<< "$resume"

if [[ "${peripheriques:-0}" -eq 0 ]]; then
    echo "UNKNOWN - ${libelle} : aucun périphérique ne correspond au filtre"
    exit $UNKNOWN
fi

if [[ "$mode" == "redondance" ]]; then
    perfdata="'peripheriques_sans_redondance'=${seuls};${seuil_warning};${seuil_critical};0 'peripheriques'=${peripheriques};;;0 'chemins'=${chemins};;;0"
    # Un périphérique à un seul chemin fonctionne encore, mais la prochaine panne le coupe
    if [[ "$seuls" -ge "$seuil_critical" ]]; then
        echo "CRITICAL - ${libelle} : ${seuls}/${peripheriques} périphérique(s) sans redondance : ${noms_seuls}| ${perfdata}"
        exit $CRITICAL
    elif [[ "$seuls" -ge "$seuil_warning" ]]; then
        echo "WARNING - ${libelle} : ${seuls}/${peripheriques} périphérique(s) sans redondance : ${noms_seuls}| ${perfdata}"
        exit $WARNING
    fi
    echo "OK - ${libelle} : ${peripheriques} périphérique(s), tous redondés (${chemins} chemins) | ${perfdata}"
    exit $OK
fi

perfdata="'chemins_defaillants'=${defaillants};${seuil_warning};${seuil_critical};0 'chemins'=${chemins};;;0 'peripheriques'=${peripheriques};;;0"
if [[ "$defaillants" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${defaillants}/${chemins} chemin(s) en défaut sur ${noms_defaillants}| ${perfdata}"
    exit $CRITICAL
elif [[ "$defaillants" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${defaillants}/${chemins} chemin(s) en défaut sur ${noms_defaillants}| ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${peripheriques} périphérique(s), ${chemins} chemin(s), ${defaillants} en défaut | ${perfdata}"
exit $OK
