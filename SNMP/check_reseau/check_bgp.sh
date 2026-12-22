#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bgp.sh
# Description : Surveille les sessions BGP d'un équipement via la BGP4-MIB :
#               voisins qui ne sont pas établis, durée d'établissement et
#               préfixes reçus. Équivalent NRPE : check_bgp_frr.sh
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bgp.sh -H <hote> [-C <communaute>] [-v <version>]
#               [-m <voisins|stabilite>] [-p <pair>] [-n <nb_attendu>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# BGP4-MIB : état de session et durée depuis le dernier changement
readonly OID_ETAT_PAIR="1.3.6.1.2.1.15.3.1.2"
readonly OID_DUREE_ETAT="1.3.6.1.2.1.15.3.1.16"

hote=""
communaute="public"
version="2c"
mode="voisins"
pair=""
nb_attendu=""
seuil_warning=""
seuil_critical=""
libelle="BGP"
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <hote> [options]

  -H  Équipement à interroger (obligatoire)
  -C  Communauté SNMP (défaut public)
  -v  Version SNMP (défaut 2c)
  -m  Mode :
        voisins    sessions qui ne sont pas en état established (défaut)
        stabilite  sessions établies depuis moins de -w secondes
  -p  Restreindre à l'adresse de ce pair
  -n  Nombre de sessions attendues
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

while getopts "H:C:v:m:p:n:w:c:l:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        C) communaute="$OPTARG" ;;
        v) version="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        p) pair="$OPTARG" ;;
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

lire() {
    snmpwalk -v "$version" -c "$communaute" -t "$delai" -r 1 -Oqn "$hote" "$1" 2>/dev/null \
        | sed -E "s|^\.?${1//./\\.}\.||; s/\"//g; s/ /\t/"
}

etats=$(lire "$OID_ETAT_PAIR")
if [[ -z "$etats" ]] || echo "$etats" | grep -qE 'No Such|No more'; then
    echo "UNKNOWN - ${libelle} : BGP4-MIB non exposée par ${hote}"
    exit $UNKNOWN
fi

# bgpPeerState : 6 = established, tout le reste est une session non opérationnelle
resultat=$(awk -F'\t' -v pair="$pair" '
    {
        adresse = $1
        if (pair != "" && adresse != pair) next
        total++
        if ($2 != 6) { hors_service++; liste = liste adresse "(" $2 ") " }
    }
    END { printf "%d|%d|%s", total+0, hors_service+0, liste }
' <<< "$etats")
IFS='|' read -r total hors_service liste <<< "$resultat"

[[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucune session BGP déclarée"; exit $UNKNOWN; }

if [[ "$mode" == "stabilite" ]]; then
    [[ -z "$seuil_warning"  ]] && seuil_warning=3600
    [[ -z "$seuil_critical" ]] && seuil_critical=300
    durees=$(lire "$OID_DUREE_ETAT")
    mini=$(awk -F'\t' -v pair="$pair" '
        { if (pair != "" && $1 != pair) next
          if ($2 !~ /^[0-9]+$/) next
          n++; if (n == 1 || $2 < mini) { mini = $2; sujet = $1 } }
        END { if (n) printf "%d|%s", mini, sujet }' <<< "$durees")
    [[ -z "$mini" ]] && { echo "UNKNOWN - ${libelle} : ancienneté des sessions non publiée par ${hote}"; exit $UNKNOWN; }
    IFS='|' read -r secondes sujet <<< "$mini"
    perfdata="'duree_etat'=${secondes}s;${seuil_warning};${seuil_critical};0 'sessions'=${total};;;0"

    # Une session récemment rétablie signale un flap
    if [[ "${secondes:-0}" -le "$seuil_critical" ]]; then
        echo "CRITICAL - ${libelle} : session ${sujet} établie depuis ${secondes}s seulement | ${perfdata}"; exit $CRITICAL
    elif [[ "${secondes:-0}" -le "$seuil_warning" ]]; then
        echo "WARNING - ${libelle} : session ${sujet} établie depuis ${secondes}s | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : ${total} session(s), la plus récente établie depuis ${secondes}s | ${perfdata}"
    exit $OK
fi

[[ -z "$seuil_warning"  ]] && seuil_warning=1
[[ -z "$seuil_critical" ]] && seuil_critical=1
perfdata="'sessions_hors_service'=${hors_service};${seuil_warning};${seuil_critical};0 'sessions'=${total};;;0"

if [[ -n "$nb_attendu" ]] && [[ "$total" -lt "$nb_attendu" ]]; then
    echo "CRITICAL - ${libelle} : ${total} session(s) déclarée(s) au lieu de ${nb_attendu} | ${perfdata}"
    exit $CRITICAL
fi
if [[ "$hors_service" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${hors_service}/${total} session(s) non établie(s) — $(echo "$liste" | cut -c1-140)| ${perfdata}"; exit $CRITICAL
elif [[ "$hors_service" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${hors_service}/${total} session(s) non établie(s) — $(echo "$liste" | cut -c1-140)| ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : ${total} session(s) BGP établie(s) | ${perfdata}"
exit $OK
