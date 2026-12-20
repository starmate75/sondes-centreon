#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_stack_switch.sh
# Description : Surveille un empilement de commutateurs et ses organes vitaux
#               par l'ENTITY-MIB : membres présents, alimentations et
#               ventilateurs déclarés. Sans équivalent NRPE : matériel fermé
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_stack_switch.sh -H <hote> -m <membres|alimentations|ventilateurs>
#               [-C <communaute>] [-v <version>] [-n <nb_attendu>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly OID_CLASSE="1.3.6.1.2.1.47.1.1.1.1.5"
readonly OID_NOM="1.3.6.1.2.1.47.1.1.1.1.7"

hote=""
mode="membres"
communaute="public"
version="2c"
nb_attendu=""
seuil_warning=""
seuil_critical=""
libelle="Stack"
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <hote> -m <mode> [options]

  -H  Commutateur à interroger (obligatoire)
  -m  Mode :
        membres       châssis déclarés dans l'empilement (défaut)
        alimentations blocs d'alimentation déclarés
        ventilateurs  ventilateurs déclarés
  -C  Communauté SNMP (défaut public)
  -v  Version SNMP (défaut 2c)
  -n  Nombre d'éléments attendu
  -w  Seuil warning en nombre d'éléments manquants
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 20)

Un équipement ne peut pas héberger d'agent : cette sonde n'a pas d'équivalent NRPE.
AIDE
}

while getopts "H:m:C:v:n:w:c:l:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        m) mode="$OPTARG" ;;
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
[[ -z "$seuil_warning"  ]] && seuil_warning=1
[[ -z "$seuil_critical" ]] && seuil_critical=1

snmpget -v "$version" -c "$communaute" -t "$delai" -r 1 -Oqv "$hote" 1.3.6.1.2.1.1.3.0 >/dev/null 2>&1 || {
    echo "CRITICAL - ${libelle} : ${hote} ne répond pas en SNMP"
    exit $CRITICAL
}

lire() {
    snmpwalk -v "$version" -c "$communaute" -t "$delai" -r 1 -Oqn "$hote" "$1" 2>/dev/null \
        | sed -E "s|^\.?${1//./\\.}\.||; s/\"//g; s/ /\t/"
}

# ENTITY-MIB, classes physiques : 3 = châssis, 6 = alimentation, 7 = ventilateur
case "$mode" in
    membres)       classe=3; sujet="membre(s) d'empilement" ;;
    alimentations) classe=6; sujet="alimentation(s)" ;;
    ventilateurs)  classe=7; sujet="ventilateur(s)" ;;
    *) echo "UNKNOWN - Mode inconnu : ${mode} (membres, alimentations, ventilateurs)"; exit $UNKNOWN ;;
esac

classes=$(lire "$OID_CLASSE")
if [[ -z "$classes" ]] || echo "$classes" | grep -qE 'No Such|No more'; then
    echo "UNKNOWN - ${libelle} : ENTITY-MIB non exposée par ${hote}"
    exit $UNKNOWN
fi
noms=$(lire "$OID_NOM")

resultat=$(awk -F'\t' -v cible="$classe" '
    NR == FNR { nom[$1] = $2; next }
    $2 == cible { total++; liste = liste (($1 in nom) ? nom[$1] : $1) " " }
    END { printf "%d|%s", total+0, liste }
' <(echo "$noms") <(echo "$classes"))
IFS='|' read -r total liste <<< "$resultat"

perfdata="'elements'=${total};;;0"

if [[ "${total:-0}" -eq 0 ]]; then
    echo "UNKNOWN - ${libelle} : aucun ${sujet} déclaré dans l'ENTITY-MIB | ${perfdata}"
    exit $UNKNOWN
fi

if [[ -n "$nb_attendu" ]]; then
    manquants=$(( nb_attendu - total ))
    [[ "$manquants" -lt 0 ]] && manquants=0
    perfdata="'elements_manquants'=${manquants};${seuil_warning};${seuil_critical};0 ${perfdata}"
    # Un membre qui disparaît de l'inventaire est un châssis tombé ou débranché
    if [[ "$manquants" -ge "$seuil_critical" ]]; then
        echo "CRITICAL - ${libelle} : ${total}/${nb_attendu} ${sujet} présent(s) — $(echo "$liste" | cut -c1-140)| ${perfdata}"; exit $CRITICAL
    elif [[ "$manquants" -ge "$seuil_warning" ]]; then
        echo "WARNING - ${libelle} : ${total}/${nb_attendu} ${sujet} présent(s) — $(echo "$liste" | cut -c1-140)| ${perfdata}"; exit $WARNING
    fi
fi

echo "OK - ${libelle} : ${total} ${sujet} présent(s) | ${perfdata}"
exit $OK
