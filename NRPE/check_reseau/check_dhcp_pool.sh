#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_dhcp_pool.sh
# Description : Mesure l'occupation des plages DHCP sur le serveur lui-même
#               (ISC dhcpd ou Kea) : baux actifs rapportés à la taille de la
#               plage, une plage saturée empêchant tout nouveau poste de sortir
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_dhcp_pool.sh [-m <occupation|service>] [-f <baux>]
#               [-C <config>] [-p <plage>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="occupation"
fichier_baux=""
fichier_config=""
plage=""
seuil_warning=80
seuil_critical=90
libelle="Plage DHCP"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        occupation baux actifs rapportés à la taille de la plage (défaut)
        service    démon DHCP actif
  -f  Fichier de baux (détecté par défaut)
  -C  Fichier de configuration déclarant les plages (détecté par défaut)
  -p  Restreindre à la plage commençant par cette adresse
  -w  Seuil warning en pourcentage (défaut 80)
  -c  Seuil critical en pourcentage (défaut 90)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

À exécuter sur le serveur DHCP.
AIDE
}

while getopts "m:f:C:p:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        f) fichier_baux="$OPTARG" ;;
        C) fichier_config="$OPTARG" ;;
        p) plage="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

if [[ "$mode" == "service" ]]; then
    command -v systemctl >/dev/null 2>&1 || { echo "UNKNOWN - systemctl introuvable"; exit $UNKNOWN; }
    for unite in isc-dhcp-server dhcpd kea-dhcp4-server; do
        etat=$(timeout 10 systemctl is-active "$unite" 2>/dev/null)
        [[ "$etat" == "active" ]] && { echo "OK - ${libelle} : ${unite} actif | 'actif'=1;;;0;1"; exit $OK; }
        timeout 10 systemctl list-unit-files 2>/dev/null | grep -q "^${unite}" && trouve="$unite"
    done
    [[ -z "${trouve:-}" ]] && { echo "UNKNOWN - ${libelle} : aucun serveur DHCP installé"; exit $UNKNOWN; }
    echo "CRITICAL - ${libelle} : ${trouve} arrêté | 'actif'=0;;;0;1"
    exit $CRITICAL
fi

[[ "$mode" != "occupation" ]] && { echo "UNKNOWN - Mode inconnu : ${mode} (occupation, service)"; exit $UNKNOWN; }

if [[ -z "$fichier_baux" ]]; then
    for candidat in /var/lib/dhcp/dhcpd.leases /var/lib/dhcpd/dhcpd.leases /var/lib/kea/kea-leases4.csv; do
        [[ -r "$candidat" ]] && { fichier_baux="$candidat"; break; }
    done
fi
[[ -z "$fichier_baux" ]] && { echo "UNKNOWN - ${libelle} : fichier de baux introuvable (préciser -f)"; exit $UNKNOWN; }
[[ ! -r "$fichier_baux" ]] && { echo "UNKNOWN - ${libelle} : ${fichier_baux} illisible (droits insuffisants)"; exit $UNKNOWN; }

maintenant=$(date -u +%s)

if [[ "$fichier_baux" == *.csv ]]; then
    # Kea tient ses baux en CSV : adresse,hwaddr,client_id,valid_lifetime,expire,...
    actifs=$(awk -F',' -v maintenant="$maintenant" -v plage="$plage" '
        NR > 1 && $5 ~ /^[0-9]+$/ && $5 > maintenant {
            if (plage != "" && $1 !~ "^" plage) next
            vus[$1] = 1
        }
        END { print length(vus) }' "$fichier_baux")
else
    # dhcpd.leases : blocs « lease <ip> { ... ends <jour> <date>; ... } »
    actifs=$(timeout "$delai" awk -v maintenant="$maintenant" -v plage="$plage" '
        /^lease/ { adresse = $2; fin = "" }
        /^  ends/ { gsub(";", "", $0); fin = $3 " " $4 }
        /^}/ {
            if (adresse == "") next
            if (plage != "" && adresse !~ "^" plage) { adresse = ""; next }
            if (fin != "") {
                gsub("/", "-", fin)
                commande = "date -u -d \"" fin "\" +%s 2>/dev/null"
                commande | getline horodatage
                close(commande)
                if (horodatage > maintenant) vus[adresse] = 1
            }
            adresse = ""
        }
        END { print length(vus) }' "$fichier_baux")
fi

[[ -z "$actifs" ]] && actifs=0

# Taille de la plage : lue dans la configuration, sinon fournie par l'appelant
if [[ -z "$fichier_config" ]]; then
    for candidat in /etc/dhcp/dhcpd.conf /etc/dhcpd.conf; do
        [[ -r "$candidat" ]] && { fichier_config="$candidat"; break; }
    done
fi

taille=0
if [[ -n "$fichier_config" && -r "$fichier_config" ]]; then
    taille=$(awk -v plage="$plage" '
        /^[[:space:]]*range/ {
            gsub(";", "", $0)
            debut = $2; fin = $3
            if (plage != "" && debut !~ "^" plage) next
            split(debut, d, "."); split(fin, f, ".")
            if (d[1] == "" || f[1] == "") next
            depart = d[1]*16777216 + d[2]*65536 + d[3]*256 + d[4]
            arrivee = f[1]*16777216 + f[2]*65536 + f[3]*256 + f[4]
            if (arrivee >= depart) total += arrivee - depart + 1
        }
        END { print total+0 }' "$fichier_config")
fi

if [[ "${taille:-0}" -eq 0 ]]; then
    echo "UNKNOWN - ${libelle} : taille de plage introuvable dans la configuration (${actifs} bail/baux actif(s))"
    exit $UNKNOWN
fi

taux=$(awk -v a="$actifs" -v t="$taille" 'BEGIN{ printf "%.1f", a*100/t }')
libres=$(( taille - actifs ))
perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'baux_actifs'=${actifs};;;0;${taille} 'adresses_libres'=${libres};;;0"

if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
    echo "CRITICAL - ${libelle} : ${actifs}/${taille} adresses attribuées (${taux}%), ${libres} libre(s) | ${perfdata}"; exit $CRITICAL
elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
    echo "WARNING - ${libelle} : ${actifs}/${taille} adresses attribuées (${taux}%), ${libres} libre(s) | ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : ${actifs}/${taille} adresses attribuées (${taux}%), ${libres} libre(s) | ${perfdata}"
exit $OK
