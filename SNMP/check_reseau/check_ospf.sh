#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ospf.sh
# Description : Surveille les adjacences OSPF d'un équipement via l'OSPF-MIB :
#               voisins qui n'ont pas atteint l'état Full et interfaces
#               déclarées. Équivalent NRPE : check_ospf_frr.sh
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_ospf.sh -H <hote> [-C <communaute>] [-v <version>]
#               [-n <nb_attendu>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# OSPF-MIB : état des adjacences et état des interfaces
readonly OID_ETAT_VOISIN="1.3.6.1.2.1.14.10.1.6"
readonly OID_ETAT_INTERFACE="1.3.6.1.2.1.14.7.1.12"

hote=""
communaute="public"
version="2c"
nb_attendu=""
seuil_warning=1
seuil_critical=1
libelle="OSPF"
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <hote> [options]

  -H  Équipement à interroger (obligatoire)
  -C  Communauté SNMP (défaut public)
  -v  Version SNMP (défaut 2c)
  -n  Nombre d'adjacences attendues
  -w  Seuil warning (défaut 1)
  -c  Seuil critical (défaut 1)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

while getopts "H:C:v:n:w:c:l:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        C) communaute="$OPTARG" ;;
        v) version="$OPTARG" ;;
        n) nb_attendu="$OPTARG" ;;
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

voisins=$(snmpwalk -v "$version" -c "$communaute" -t "$delai" -r 1 -Oqn "$hote" "$OID_ETAT_VOISIN" 2>/dev/null \
    | sed -E "s|^\.?${OID_ETAT_VOISIN//./\\.}\.||; s/ /\t/")

if [[ -z "$voisins" ]] || echo "$voisins" | grep -qE 'No Such|No more'; then
    echo "UNKNOWN - ${libelle} : OSPF-MIB non exposée par ${hote}"
    exit $UNKNOWN
fi

# ospfNbrState : 8 = full, 2 = 2-way (normal sur un réseau à accès multiple)
resultat=$(awk -F'\t' '
    { total++
      if ($2 == 8) complets++
      else if ($2 == 2) deux_voies++
      else { incomplets++; liste = liste $1 "(" $2 ") " } }
    END { printf "%d|%d|%d|%d|%s", total+0, complets+0, deux_voies+0, incomplets+0, liste }
' <<< "$voisins")
IFS='|' read -r total complets deux_voies incomplets liste <<< "$resultat"

interfaces=$(snmpwalk -v "$version" -c "$communaute" -t "$delai" -r 1 -Oqn "$hote" "$OID_ETAT_INTERFACE" 2>/dev/null | grep -c .)
perfdata="'adjacences_incompletes'=${incomplets};${seuil_warning};${seuil_critical};0 'adjacences'=${total};;;0 'adjacences_full'=${complets};;;0 'interfaces'=${interfaces:-0};;;0"

if [[ -n "$nb_attendu" ]] && [[ "$total" -lt "$nb_attendu" ]]; then
    echo "CRITICAL - ${libelle} : ${total} adjacence(s) au lieu de ${nb_attendu} attendues | ${perfdata}"
    exit $CRITICAL
fi
if [[ "$incomplets" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${incomplets}/${total} adjacence(s) incomplète(s) — $(echo "$liste" | cut -c1-140)| ${perfdata}"; exit $CRITICAL
elif [[ "$incomplets" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${incomplets}/${total} adjacence(s) incomplète(s) — $(echo "$liste" | cut -c1-140)| ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : ${complets} adjacence(s) Full, ${deux_voies} en 2-way, ${interfaces:-0} interface(s) | ${perfdata}"
exit $OK
