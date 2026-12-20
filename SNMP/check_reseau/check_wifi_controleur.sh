#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_wifi_controleur.sh
# Description : Surveille un contrôleur Wi-Fi via les OID du constructeur :
#               bornes déclarées et joignables, clients associés. Sans
#               équivalent NRPE : contrôleur propriétaire sans agent
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_wifi_controleur.sh -H <hote> -m <bornes|clients>
#               -o <oid> [-C <communaute>] [-v <version>] [-e <etats_ok>]
#               [-n <nb_attendu>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
mode="bornes"
oid=""
communaute="public"
version="2c"
etats_ok="1"
nb_attendu=""
seuil_warning=""
seuil_critical=""
libelle="Wi-Fi"
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <hote> -m <mode> -o <oid> [options]

  -H  Contrôleur à interroger (obligatoire)
  -m  Mode :
        bornes  bornes déclarées et leur état (défaut)
        clients nombre de clients associés
  -o  OID à parcourir (obligatoire) — dépend du constructeur :
        Cisco WLC   bornes  : 1.3.6.1.4.1.14179.2.2.1.1.6
        Aruba       bornes  : 1.3.6.1.4.1.14823.2.2.1.5.2.1.1.1.19
        UniFi       clients : 1.3.6.1.4.1.41112.1.6.1.2.1.8
  -C  Communauté SNMP (défaut public)
  -v  Version SNMP (défaut 2c)
  -e  Valeurs d'état considérées comme normales, séparées par des virgules (défaut 1)
  -n  Nombre de bornes attendu (mode bornes)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 20)

Chaque constructeur publie ses propres OID : il n'existe pas de MIB standard
pour les contrôleurs Wi-Fi, d'où l'OID en paramètre obligatoire.
AIDE
}

while getopts "H:m:o:C:v:e:n:w:c:l:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        o) oid="$OPTARG" ;;
        C) communaute="$OPTARG" ;;
        v) version="$OPTARG" ;;
        e) etats_ok="$OPTARG" ;;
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
[[ -z "$oid"  ]] && { echo "UNKNOWN - OID manquant (-o), il dépend du constructeur"; exit $UNKNOWN; }
command -v snmpwalk >/dev/null 2>&1 || { echo "UNKNOWN - snmpwalk introuvable (paquet snmp)"; exit $UNKNOWN; }
command -v snmpget  >/dev/null 2>&1 || { echo "UNKNOWN - snmpget introuvable (paquet snmp)";  exit $UNKNOWN; }

snmpget -v "$version" -c "$communaute" -t "$delai" -r 1 -Oqv "$hote" 1.3.6.1.2.1.1.3.0 >/dev/null 2>&1 || {
    echo "CRITICAL - ${libelle} : ${hote} ne répond pas en SNMP"
    exit $CRITICAL
}

valeurs=$(snmpwalk -v "$version" -c "$communaute" -t "$delai" -r 1 -Oqn "$hote" "$oid" 2>/dev/null \
    | sed -E "s|^\.?${oid//./\\.}\.||; s/\"//g; s/ /\t/")

if [[ -z "$valeurs" ]] || echo "$valeurs" | grep -qE 'No Such|No more'; then
    echo "UNKNOWN - ${libelle} : OID ${oid} inconnu de ${hote}"
    exit $UNKNOWN
fi

if [[ "$mode" == "clients" ]]; then
    [[ -z "$seuil_warning"  ]] && seuil_warning=500
    [[ -z "$seuil_critical" ]] && seuil_critical=1000
    total=$(awk -F'\t' '$2 ~ /^[0-9]+$/ { somme += $2 } END { print somme+0 }' <<< "$valeurs")
    bornes=$(echo "$valeurs" | grep -c .)
    perfdata="'clients'=${total};${seuil_warning};${seuil_critical};0 'bornes'=${bornes};;;0"

    if [[ "$total" -ge "$seuil_critical" ]]; then
        echo "CRITICAL - ${libelle} : ${total} client(s) associé(s) sur ${bornes} borne(s) | ${perfdata}"; exit $CRITICAL
    elif [[ "$total" -ge "$seuil_warning" ]]; then
        echo "WARNING - ${libelle} : ${total} client(s) associé(s) sur ${bornes} borne(s) | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : ${total} client(s) associé(s) sur ${bornes} borne(s) | ${perfdata}"
    exit $OK
fi

[[ "$mode" != "bornes" ]] && { echo "UNKNOWN - Mode inconnu : ${mode} (bornes, clients)"; exit $UNKNOWN; }
[[ -z "$seuil_warning"  ]] && seuil_warning=1
[[ -z "$seuil_critical" ]] && seuil_critical=2

resultat=$(awk -F'\t' -v ok="$etats_ok" '
    BEGIN { n = split(ok, tableau, ","); for (i = 1; i <= n; i++) normal[tableau[i]] = 1 }
    { total++
      valeur = $2; gsub(/^ +| +$/, "", valeur)
      if (!(valeur in normal)) { hors_service++; liste = liste $1 "=" valeur " " } }
    END { printf "%d|%d|%s", total+0, hors_service+0, liste }
' <<< "$valeurs")
IFS='|' read -r total hors_service liste <<< "$resultat"

perfdata="'bornes_hors_service'=${hors_service};${seuil_warning};${seuil_critical};0 'bornes'=${total};;;0"

if [[ -n "$nb_attendu" ]] && [[ "$total" -lt "$nb_attendu" ]]; then
    echo "CRITICAL - ${libelle} : ${total} borne(s) déclarée(s) au lieu de ${nb_attendu} | ${perfdata}"
    exit $CRITICAL
fi
if [[ "$hors_service" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${hors_service}/${total} borne(s) hors service — $(echo "$liste" | cut -c1-140)| ${perfdata}"; exit $CRITICAL
elif [[ "$hors_service" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${hors_service}/${total} borne(s) hors service — $(echo "$liste" | cut -c1-140)| ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : ${total} borne(s), toutes opérationnelles | ${perfdata}"
exit $OK
