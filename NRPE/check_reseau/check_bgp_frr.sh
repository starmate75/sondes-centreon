#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bgp_frr.sh
# Description : Surveille les sessions BGP d'un routeur Linux sous FRR ou Quagga
#               depuis la machine elle-même : voisins non établis, préfixes reçus
#               et stabilité des sessions. Équivalent NRPE de check_bgp.sh
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_bgp_frr.sh [-m <voisins|prefixes|stabilite>] [-p <pair>]
#               [-n <nb_attendu>] [-V <vrf>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="voisins"
pair=""
nb_attendu=""
vrf=""
seuil_warning=""
seuil_critical=""
libelle="BGP"
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        voisins   sessions qui ne sont pas en état Established (défaut)
        prefixes  préfixes reçus du pair indiqué
        stabilite session établie depuis trop peu de temps (flap)
  -p  Restreindre à l'adresse de ce pair
  -n  Nombre de sessions attendues
  -V  VRF à interroger
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 20)

À exécuter sur le routeur. Nécessite vtysh et l'appartenance au groupe frrvty.
AIDE
}

while getopts "m:p:n:V:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        p) pair="$OPTARG" ;;
        n) nb_attendu="$OPTARG" ;;
        V) vrf="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v vtysh >/dev/null 2>&1 || { echo "UNKNOWN - vtysh introuvable (FRR ou Quagga absent)"; exit $UNKNOWN; }
command -v jq    >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

commande="show bgp summary json"
[[ -n "$vrf" ]] && commande="show bgp vrf ${vrf} summary json"

sortie=$(timeout "$delai" vtysh -c "$commande" 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if echo "$sortie" | grep -qiE 'permission denied|cannot connect|no such'; then
    echo "UNKNOWN - ${libelle} : vtysh inaccessible (droits ou démon bgpd arrêté)"
    exit $UNKNOWN
fi
if ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
    echo "CRITICAL - ${libelle} : réponse de vtysh illisible ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

# FRR range les pairs par famille d'adresses : on agrège ipv4Unicast et ipv6Unicast
pairs=$(echo "$sortie" | jq -r --arg pair "$pair" '
    [ (.ipv4Unicast.peers // {} | to_entries[]), (.ipv6Unicast.peers // {} | to_entries[]) ]
    | .[]
    | select($pair == "" or .key == $pair)
    | [ .key, (.value.state // .value.bgpState // "?"), (.value.pfxRcd // 0), (.value.peerUptimeMsec // 0) ]
    | @tsv')

[[ -z "$pairs" ]] && { echo "UNKNOWN - ${libelle} : aucune session BGP déclarée"; exit $UNKNOWN; }

total=0; hors_service=""; prefixes_total=0; uptime_mini=""; pair_mini=""
while IFS=$'\t' read -r adresse etat prefixes uptime; do
    [[ -z "$adresse" ]] && continue
    total=$((total + 1))
    [[ "$etat" != "Established" ]] && hors_service+="${adresse}(${etat}) "
    prefixes_total=$(( prefixes_total + ${prefixes:-0} ))
    if [[ -z "$uptime_mini" ]] || [[ "${uptime:-0}" -lt "$uptime_mini" ]]; then
        uptime_mini="${uptime:-0}"; pair_mini="$adresse"
    fi
done <<< "$pairs"

case "$mode" in
    voisins)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        nombre=$(echo "$hors_service" | wc -w)
        perfdata="'sessions_hors_service'=${nombre};${seuil_warning};${seuil_critical};0 'sessions'=${total};;;0 'prefixes'=${prefixes_total};;;0"

        if [[ -n "$nb_attendu" ]] && [[ "$total" -lt "$nb_attendu" ]]; then
            echo "CRITICAL - ${libelle} : ${total} session(s) déclarée(s) au lieu de ${nb_attendu} | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} session(s) non établie(s) — $(echo "$hors_service" | cut -c1-140)| ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre}/${total} session(s) non établie(s) — $(echo "$hors_service" | cut -c1-140)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} session(s) établie(s), ${prefixes_total} préfixe(s) reçu(s) | ${perfdata}"
        exit $OK
        ;;

    prefixes)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=0
        perfdata="'prefixes'=${prefixes_total};${seuil_warning};${seuil_critical};0 'sessions'=${total};;;0"
        # Un effondrement du nombre de préfixes annonce une perte de route
        if [[ "$prefixes_total" -le "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${prefixes_total} préfixe(s) reçu(s) | ${perfdata}"; exit $CRITICAL
        elif [[ "$prefixes_total" -le "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${prefixes_total} préfixe(s) reçu(s) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${prefixes_total} préfixe(s) reçu(s) sur ${total} session(s) | ${perfdata}"
        exit $OK
        ;;

    stabilite)
        [[ -z "$seuil_warning"  ]] && seuil_warning=3600
        [[ -z "$seuil_critical" ]] && seuil_critical=300
        secondes=$(( ${uptime_mini:-0} / 1000 ))
        perfdata="'duree_etat'=${secondes}s;${seuil_warning};${seuil_critical};0 'sessions'=${total};;;0"

        if [[ "$secondes" -le "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : session ${pair_mini} établie depuis ${secondes}s seulement | ${perfdata}"; exit $CRITICAL
        elif [[ "$secondes" -le "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : session ${pair_mini} établie depuis ${secondes}s | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} session(s), la plus récente établie depuis ${secondes}s | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (voisins, prefixes, stabilite)"
        exit $UNKNOWN
        ;;
esac
