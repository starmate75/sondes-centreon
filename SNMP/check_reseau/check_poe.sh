#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_poe.sh
# Description : Mesure la consommation PoE d'un commutateur via la POWER-ETHERNET
#               MIB : puissance consommée rapportée au budget disponible et
#               ports en défaut d'alimentation. Sans équivalent NRPE
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_poe.sh -H <hote> [-m <budget|ports>] [-C <communaute>]
#               [-v <version>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# POWER-ETHERNET-MIB : budget déclaré, consommation et état des ports
readonly OID_PUISSANCE_MAX="1.3.6.1.2.1.105.1.3.1.1.2"
readonly OID_PUISSANCE_UTILISEE="1.3.6.1.2.1.105.1.3.1.1.4"
readonly OID_ETAT_PORT="1.3.6.1.2.1.105.1.1.1.6"

hote=""
mode="budget"
communaute="public"
version="2c"
seuil_warning=""
seuil_critical=""
libelle="PoE"
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <hote> [options]

  -H  Commutateur à interroger (obligatoire)
  -m  Mode :
        budget puissance consommée par rapport au budget, en % (défaut)
        ports  ports en défaut d'alimentation
  -C  Communauté SNMP (défaut public)
  -v  Version SNMP (défaut 2c)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 20)

Un commutateur ne peut pas héberger d'agent : sonde sans équivalent NRPE.
AIDE
}

while getopts "H:m:C:v:w:c:l:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        C) communaute="$OPTARG" ;;
        v) version="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$hote" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }
command -v snmpwalk >/dev/null 2>&1 || { echo "UNKNOWN - snmpwalk introuvable (paquet snmp)"; exit $UNKNOWN; }
command -v snmpget  >/dev/null 2>&1 || { echo "UNKNOWN - snmpget introuvable (paquet snmp)";  exit $UNKNOWN; }

snmpget -v "$version" -c "$communaute" -t "$delai" -r 1 -Oqv "$hote" 1.3.6.1.2.1.1.3.0 >/dev/null 2>&1 || {
    echo "CRITICAL - ${libelle} : ${hote} ne répond pas en SNMP"
    exit $CRITICAL
}

lire() {
    snmpwalk -v "$version" -c "$communaute" -t "$delai" -r 1 -Oqn "$hote" "$1" 2>/dev/null \
        | sed -E "s|^\.?${1//./\\.}\.||; s/ /\t/"
}

if [[ "$mode" == "ports" ]]; then
    [[ -z "$seuil_warning"  ]] && seuil_warning=1
    [[ -z "$seuil_critical" ]] && seuil_critical=3
    etats=$(lire "$OID_ETAT_PORT")
    if [[ -z "$etats" ]] || echo "$etats" | grep -qE 'No Such|No more'; then
        echo "UNKNOWN - ${libelle} : POWER-ETHERNET-MIB non exposée par ${hote}"
        exit $UNKNOWN
    fi

    # pethPsePortDetectionStatus : 1 disabled, 2 searching, 3 deliveringPower,
    # 4 fault, 5 test, 6 otherFault
    resultat=$(awk -F'\t' '
        { total++
          if ($2 == 3) alimentes++
          else if ($2 == 4 || $2 == 6) { defauts++; liste = liste $1 " " } }
        END { printf "%d|%d|%d|%s", total+0, alimentes+0, defauts+0, liste }
    ' <<< "$etats")
    IFS='|' read -r total alimentes defauts liste <<< "$resultat"
    perfdata="'ports_en_defaut'=${defauts};${seuil_warning};${seuil_critical};0 'ports_alimentes'=${alimentes};;;0 'ports'=${total};;;0"

    if [[ "$defauts" -ge "$seuil_critical" ]]; then
        echo "CRITICAL - ${libelle} : ${defauts} port(s) en défaut d'alimentation — $(echo "$liste" | cut -c1-140)| ${perfdata}"; exit $CRITICAL
    elif [[ "$defauts" -ge "$seuil_warning" ]]; then
        echo "WARNING - ${libelle} : ${defauts} port(s) en défaut d'alimentation — $(echo "$liste" | cut -c1-140)| ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : ${alimentes}/${total} port(s) alimenté(s), aucun en défaut | ${perfdata}"
    exit $OK
fi

[[ "$mode" != "budget" ]] && { echo "UNKNOWN - Mode inconnu : ${mode} (budget, ports)"; exit $UNKNOWN; }
[[ -z "$seuil_warning"  ]] && seuil_warning=80
[[ -z "$seuil_critical" ]] && seuil_critical=90

budgets=$(lire "$OID_PUISSANCE_MAX")
consommations=$(lire "$OID_PUISSANCE_UTILISEE")
if [[ -z "$budgets" ]] || echo "$budgets" | grep -qE 'No Such|No more'; then
    echo "UNKNOWN - ${libelle} : POWER-ETHERNET-MIB non exposée par ${hote}"
    exit $UNKNOWN
fi

budget_total=$(awk -F'\t' '$2 ~ /^[0-9]+$/ { somme += $2 } END { print somme+0 }' <<< "$budgets")
consomme=$(awk -F'\t' '$2 ~ /^[0-9]+$/ { somme += $2 } END { print somme+0 }' <<< "$consommations")

[[ "${budget_total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : budget PoE non publié"; exit $UNKNOWN; }
taux=$(awk -v c="$consomme" -v b="$budget_total" 'BEGIN{ printf "%.1f", c*100/b }')
perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'consommation'=${consomme}W;;;0;${budget_total} 'budget'=${budget_total}W;;;0"

# Au-delà du budget, le commutateur coupe l'alimentation des derniers ports branchés
if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
    echo "CRITICAL - ${libelle} : ${consomme}W sur ${budget_total}W (${taux}%), risque de coupure de ports | ${perfdata}"; exit $CRITICAL
elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
    echo "WARNING - ${libelle} : ${consomme}W sur ${budget_total}W (${taux}%) | ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : ${consomme}W sur ${budget_total}W (${taux}%) | ${perfdata}"
exit $OK
