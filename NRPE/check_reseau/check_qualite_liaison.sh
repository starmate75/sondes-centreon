#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_qualite_liaison.sh
# Description : Mesure la qualité d'une liaison entre deux sites depuis l'hôte :
#               latence, gigue, perte de paquets et note MOS estimée, indicateur
#               déterminant pour la voix sur IP
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_qualite_liaison.sh -H <destination> [-m <mos|latence|gigue|perte>]
#               [-n <nb_paquets>] [-i <intervalle>] [-s <taille>] [-I <interface>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

destination=""
mode="mos"
paquets=20
intervalle="0.2"
taille=64
interface=""
seuil_warning=""
seuil_critical=""
libelle=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <destination> [options]

  -H  Destination à sonder (obligatoire)
  -m  Mode :
        mos     note de qualité estimée, de 1 à 4,4 (défaut)
        latence temps de réponse moyen, en ms
        gigue   variation du temps de réponse, en ms
        perte   taux de perte de paquets, en pourcentage
  -n  Nombre de paquets (défaut 20)
  -i  Intervalle entre paquets, en secondes (défaut 0.2)
  -s  Taille des paquets (défaut 64)
  -I  Interface source
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

La note MOS est estimée à partir de la latence, de la gigue et des pertes
selon le modèle E simplifié de l'UIT-T G.107.
AIDE
}

while getopts "H:m:n:i:s:I:w:c:l:t:h" opt; do
    case $opt in
        H) destination="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        n) paquets="$OPTARG" ;;
        i) intervalle="$OPTARG" ;;
        s) taille="$OPTARG" ;;
        I) interface="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$destination" ]] && { echo "UNKNOWN - Destination manquante (-H)"; exit $UNKNOWN; }
command -v ping >/dev/null 2>&1 || { echo "UNKNOWN - ping introuvable"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Liaison ${destination}"

arguments=(-c "$paquets" -i "$intervalle" -s "$taille" -q -W 2)
[[ -n "$interface" ]] && arguments+=(-I "$interface")

sortie=$(LC_ALL=C timeout "$delai" ping "${arguments[@]}" "$destination" 2>&1)
code=$?
if [[ $code -eq 124 ]]; then
    echo "CRITICAL - ${libelle} : mesure interrompue après ${delai}s"
    exit $CRITICAL
fi
if echo "$sortie" | grep -qiE 'unknown host|name or service not known'; then
    echo "UNKNOWN - ${libelle} : destination inconnue"
    exit $UNKNOWN
fi

perte=$(echo "$sortie" | grep -oE '[0-9.]+% packet loss' | grep -oE '^[0-9.]+')
[[ -z "$perte" ]] && perte=100

# rtt min/avg/max/mdev = 1.234/2.345/3.456/0.567 ms
statistiques=$(echo "$sortie" | grep -E '^(rtt|round-trip)' | sed -E 's/.*= //; s/ ms//')
if [[ -n "$statistiques" ]]; then
    IFS='/' read -r latence_min latence_moy latence_max gigue <<< "$statistiques"
fi
[[ -z "${latence_moy:-}" ]] && latence_moy=0
[[ -z "${gigue:-}" ]] && gigue=0

if awk -v p="$perte" 'BEGIN{ exit !(p >= 100) }'; then
    echo "CRITICAL - ${libelle} : 100% de perte, destination injoignable | 'perte'=100%;;;0;100 'latence'=0ms;;;0 'gigue'=0ms;;;0 'mos'=1.0;;;0;4.4"
    exit $CRITICAL
fi

# Modèle E simplifié : le retard effectif intègre la gigue, puis les pertes
# dégradent le facteur R, converti en note MOS
mos=$(awk -v latence="$latence_moy" -v gigue="$gigue" -v perte="$perte" 'BEGIN {
    retard_effectif = latence + 2 * gigue + 10
    if (retard_effectif < 160) penalite = retard_effectif / 40
    else penalite = (retard_effectif - 120) / 10
    facteur = 93.2 - penalite - (2.5 * perte * 2)
    if (facteur < 0) facteur = 0
    if (facteur > 100) facteur = 100
    if (facteur < 6.5) note = 1.0
    else if (facteur > 100) note = 4.5
    else note = 1 + 0.035 * facteur + facteur * (facteur - 60) * (100 - facteur) * 0.000007
    printf "%.2f", note
}')

perfdata="'mos'=${mos};;;0;4.4 'latence'=${latence_moy}ms;;;0 'gigue'=${gigue}ms;;;0 'perte'=${perte}%;;;0;100"

case "$mode" in
    mos)
        [[ -z "$seuil_warning"  ]] && seuil_warning=3.6
        [[ -z "$seuil_critical" ]] && seuil_critical=3.1
        # Une note BASSE traduit une liaison inutilisable pour la voix
        if awk -v v="$mos" -v s="$seuil_critical" 'BEGIN{ exit !(v <= s) }'; then
            echo "CRITICAL - ${libelle} : note MOS ${mos} (latence ${latence_moy} ms, gigue ${gigue} ms, ${perte}% de perte) | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$mos" -v s="$seuil_warning" 'BEGIN{ exit !(v <= s) }'; then
            echo "WARNING - ${libelle} : note MOS ${mos} (latence ${latence_moy} ms, gigue ${gigue} ms, ${perte}% de perte) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : note MOS ${mos}, latence ${latence_moy} ms, gigue ${gigue} ms, ${perte}% de perte | ${perfdata}"
        exit $OK
        ;;
    latence|gigue|perte)
        case "$mode" in
            latence) valeur="$latence_moy"; unite="ms"; defaut_w=100; defaut_c=200 ;;
            gigue)   valeur="$gigue";       unite="ms"; defaut_w=20;  defaut_c=50 ;;
            perte)   valeur="$perte";       unite="%";  defaut_w=1;   defaut_c=5 ;;
        esac
        [[ -z "$seuil_warning"  ]] && seuil_warning="$defaut_w"
        [[ -z "$seuil_critical" ]] && seuil_critical="$defaut_c"

        if awk -v v="$valeur" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${mode} de ${valeur}${unite} (MOS ${mos}) | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$valeur" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${mode} de ${valeur}${unite} (MOS ${mos}) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${mode} de ${valeur}${unite}, note MOS ${mos} | ${perfdata}"
        exit $OK
        ;;
    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (mos, latence, gigue, perte)"
        exit $UNKNOWN
        ;;
esac
