#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ipsec.sh
# Description : Surveille les tunnels IPsec d'une passerelle Linux (strongSwan,
#               libreswan) : associations montées, tunnels attendus absents et
#               volume transporté
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_ipsec.sh [-m <tunnels|volume|duree>] [-n <nom_connexion>]
#               [-N <nb_attendu>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="tunnels"
connexion=""
nb_attendu=""
seuil_warning=""
seuil_critical=""
libelle="IPsec"
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        tunnels associations de sécurité montées (défaut)
        volume  volume transporté par le tunnel, en Mo
        duree   ancienneté de la plus jeune association, en secondes
  -n  Restreindre à cette connexion
  -N  Nombre de tunnels attendus
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 20)

À exécuter sur la passerelle VPN. Nécessite les droits root.
AIDE
}

while getopts "m:n:N:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) connexion="$OPTARG" ;;
        N) nb_attendu="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

outil=""
for candidat in swanctl ipsec; do
    command -v "$candidat" >/dev/null 2>&1 && { outil="$candidat"; break; }
done
[[ -z "$outil" ]] && { echo "UNKNOWN - ${libelle} : ni swanctl ni ipsec trouvés"; exit $UNKNOWN; }

if [[ "$outil" == "swanctl" ]]; then
    sortie=$(timeout "$delai" sudo -n swanctl --list-sas 2>&1)
else
    sortie=$(timeout "$delai" sudo -n ipsec statusall 2>&1)
fi
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if echo "$sortie" | grep -qiE 'sudo:|permission denied|command not found'; then
    echo "UNKNOWN - ${libelle} : droits root nécessaires pour ${outil}"
    exit $UNKNOWN
fi
if echo "$sortie" | grep -qiE 'daemon is not running|connection refused|no connection'; then
    echo "CRITICAL - ${libelle} : démon IPsec arrêté ou injoignable"
    exit $CRITICAL
fi

# Bloc de chaque association retenue : l'état, l'âge et les octets sont sur des
# lignes distinctes, seules les premières portant toujours le nom de la connexion
if [[ "$outil" == "swanctl" ]]; then
    lignes=$(echo "$sortie" | awk -v nom="$connexion" '
        function vider() { if (bloc != "" && (nom == "" || index(bloc, nom))) printf "%s", bloc; bloc = "" }
        /^[^ \t].*: #[0-9]+,/ { vider(); actif = 1 }
        actif { bloc = bloc $0 "\n" }
        END { vider() }')
else
    lignes=$(echo "$sortie" | grep -E '^ *[^ ]+[[{][0-9]+[]}]:')
    [[ -n "$connexion" ]] && lignes=$(echo "$lignes" | grep -F "$connexion")
fi
montes=$(echo "$lignes" | grep -c 'INSTALLED')
etablis=$(echo "$lignes" | grep -c 'ESTABLISHED')
[[ -z "$lignes" ]] && { montes=0; etablis=0; }

case "$mode" in
    tunnels)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        perfdata="'tunnels_montes'=${montes};;;0 'associations_etablies'=${etablis};;;0"

        if [[ -n "$nb_attendu" ]]; then
            manquants=$(( nb_attendu - montes ))
            [[ "$manquants" -lt 0 ]] && manquants=0
            perfdata="'tunnels_manquants'=${manquants};${seuil_warning};${seuil_critical};0 ${perfdata}"
            if [[ "$manquants" -ge "$seuil_critical" ]]; then
                echo "CRITICAL - ${libelle} : ${montes} tunnel(s) monté(s) au lieu de ${nb_attendu} | ${perfdata}"; exit $CRITICAL
            elif [[ "$manquants" -ge "$seuil_warning" ]]; then
                echo "WARNING - ${libelle} : ${montes} tunnel(s) monté(s) au lieu de ${nb_attendu} | ${perfdata}"; exit $WARNING
            fi
            echo "OK - ${libelle} : ${montes}/${nb_attendu} tunnel(s) monté(s) | ${perfdata}"
            exit $OK
        fi

        if [[ "$montes" -eq 0 ]]; then
            echo "CRITICAL - ${libelle} : aucun tunnel monté${connexion:+ pour ${connexion}} | ${perfdata}"
            exit $CRITICAL
        fi
        echo "OK - ${libelle} : ${montes} tunnel(s) monté(s), ${etablis} association(s) établie(s) | ${perfdata}"
        exit $OK
        ;;

    volume)
        [[ -z "$seuil_warning"  ]] && seuil_warning=""
        # swanctl affiche « 1234 bytes_i (12 pkts) 5678 bytes_o »
        octets=$(echo "$lignes" | grep -oE '[0-9]+ bytes(_[io])?' | grep -oE '^[0-9]+' | awk '{ somme += $1 } END { print somme+0 }')
        mo=$(awk -v o="${octets:-0}" 'BEGIN{ printf "%.2f", o/1048576 }')
        perfdata="'volume'=${mo}MB;${seuil_warning};${seuil_critical};0 'tunnels'=${montes};;;0"

        if [[ "$montes" -eq 0 ]]; then
            echo "CRITICAL - ${libelle} : aucun tunnel monté, volume nul | ${perfdata}"
            exit $CRITICAL
        fi
        # Un tunnel monté sans trafic peut signaler un routage cassé côté distant
        if [[ "${octets:-0}" -eq 0 ]]; then
            echo "WARNING - ${libelle} : ${montes} tunnel(s) monté(s) mais aucun octet transporté | ${perfdata}"
            exit $WARNING
        fi
        if [[ -n "$seuil_critical" ]] && awk -v v="$mo" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${mo} Mo transportés sur ${montes} tunnel(s) | ${perfdata}"; exit $CRITICAL
        elif [[ -n "$seuil_warning" ]] && awk -v v="$mo" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${mo} Mo transportés sur ${montes} tunnel(s) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${mo} Mo transportés sur ${montes} tunnel(s) | ${perfdata}"
        exit $OK
        ;;

    duree)
        [[ -z "$seuil_warning"  ]] && seuil_warning=300
        [[ -z "$seuil_critical" ]] && seuil_critical=60
        # Les durées apparaissent sous la forme « 3600s ago » ou « established 1234 seconds ago »
        mini=$(echo "$lignes" | grep -oiE 'established [0-9]+ ?[a-z]+ ago' | awk '
            { valeur = $2 + 0; unite = ($3 == "ago") ? "s" : $3
              if (unite ~ /^min/) valeur *= 60; else if (unite ~ /^hour/) valeur *= 3600; else if (unite ~ /^day/) valeur *= 86400
              print valeur }' | sort -n | head -1)
        [[ -z "$mini" ]] && { echo "UNKNOWN - ${libelle} : durées non exploitables dans la sortie de ${outil}"; exit $UNKNOWN; }
        perfdata="'duree_min'=${mini}s;${seuil_warning};${seuil_critical};0 'tunnels'=${montes};;;0"

        if [[ "$mini" -le "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : association renégociée il y a ${mini}s, tunnel instable | ${perfdata}"; exit $CRITICAL
        elif [[ "$mini" -le "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : association renégociée il y a ${mini}s | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : plus jeune association établie depuis ${mini}s | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (tunnels, volume, duree)"
        exit $UNKNOWN
        ;;
esac
