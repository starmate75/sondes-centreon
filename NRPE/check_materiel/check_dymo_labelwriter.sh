#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_dymo_labelwriter.sh
# Description : Surveille une étiqueteuse DYMO LabelWriter 550 / 550 Turbo / 5XL
#               en réseau (protocole DYMO, TCP 9100), sans SNMP : étiquettes
#               restantes, état du rouleau (absent, vide, bourrage, capot
#               ouvert, non DYMO), surchauffe de la tête, tension
# Date        : 2026-10-28
# Version     : 1.0
# Usage       : ./check_dymo_labelwriter.sh -H <etiqueteuse> [-p <port>]
#               [-w <restantes>] [-c <restantes>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
port=9100
seuil_warning=50
seuil_critical=10
libelle=""
delai=5

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <etiqueteuse> [options]

  -H  Adresse de l'étiqueteuse (obligatoire)
  -p  Port du protocole DYMO (défaut 9100)
  -w  Seuil warning : étiquettes restantes, inclus (défaut 50)
  -c  Seuil critical : étiquettes restantes, inclus (défaut 10)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum par lecture, en secondes (défaut 5)

L'état est lu en mode passif (ESC A 0) : la sonde ne prend pas le verrou de
l'étiqueteuse et ne gêne pas une impression en cours. Prérequis : bash avec
/dev/tcp, od, timeout.
AIDE
}

while getopts "H:p:w:c:l:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        p) port="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$hote" ]] && { echo "UNKNOWN - Étiqueteuse manquante (-H)"; exit $UNKNOWN; }
[[ "$seuil_warning" =~ ^[0-9]+$ && "$seuil_critical" =~ ^[0-9]+$ ]] \
    || { echo "UNKNOWN - Seuils non numériques (-w ${seuil_warning} -c ${seuil_critical})"; exit $UNKNOWN; }
command -v od >/dev/null 2>&1 || { echo "UNKNOWN - od introuvable (coreutils)"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Étiqueteuse ${hote}"

tampon=$(mktemp) || { echo "UNKNOWN - Fichier temporaire impossible"; exit $UNKNOWN; }
trap 'rm -f "$tampon"' EXIT

# Envoie une commande et lit la réponse de taille fixe dans le tampon
# Retour : 0 lu, 1 injoignable, 2 réponse incomplète
interroger() {
    local commande="$1" taille="$2"
    # /dev/tcp n'a pas de délai de connexion : un hôte muet bloquerait la sonde
    timeout "$delai" bash -c "exec 3<>'/dev/tcp/${hote}/${port}'" 2>/dev/null || return 1
    { exec 3<>"/dev/tcp/${hote}/${port}"; } 2>/dev/null || return 1
    printf '%b' "$commande" >&3
    timeout "$delai" head -c "$taille" <&3 > "$tampon" 2>/dev/null
    exec 3>&-
    [[ $(stat -c %s "$tampon" 2>/dev/null) -eq $taille ]] || return 2
    return 0
}

# Lit un entier non signé petit-boutiste de 1 ou 2 octets dans le tampon
octet() {
    od -An -tu"$2" -j"$1" -N"$2" --endian=little "$tampon" 2>/dev/null | tr -d ' '
}

# Libellé de l'état de la baie (octet 10 de la réponse à ESC A)
libelle_baie() {
    case "$1" in
        0) echo "état du rouleau inconnu" ;;
        1) echo "capot ouvert" ;;
        2) echo "aucun rouleau" ;;
        3) echo "rouleau mal inséré" ;;
        4) echo "rouleau présent, état inconnu" ;;
        5) echo "rouleau vide" ;;
        6) echo "rouleau presque vide" ;;
        7) echo "rouleau bas" ;;
        8) echo "rouleau OK" ;;
        9) echo "bourrage" ;;
        10) echo "rouleau non DYMO (refusé)" ;;
        *) echo "état du rouleau ${1}" ;;
    esac
}

# La première réponse après une période d'inactivité annonce « aucun rouleau »
# sans SKU alors que le rouleau est en place (constaté le 28/10/2026) : toute
# anomalie est relue jusqu'à deux fois avant d'être crue.
for essai in 1 2 3; do
    interroger '\x1bA\x00' 32
    code=$?
    if [[ $code -eq 1 ]]; then
        echo "CRITICAL - ${libelle} : injoignable sur le port ${port}"
        exit $CRITICAL
    fi
    if [[ $code -eq 0 ]]; then
        baie=$(octet 10 1)
        sku=$(dd if="$tampon" bs=1 skip=11 count=12 status=none 2>/dev/null | tr -d '\0')
        [[ "$baie" =~ ^[678]$ && -n "$sku" ]] && break
    fi
    [[ $essai -lt 3 ]] && sleep 1
done
[[ $code -eq 2 ]] && { echo "UNKNOWN - ${libelle} : réponse d'état incomplète"; exit $UNKNOWN; }

moteur=$(octet 0 1)
tete=$(octet 8 1)
restantes=$(octet 27 2)
tension=$(( $(octet 30 1) & 15 ))

# Capacité du rouleau, lue sur sa puce NFC (ESC U, nombre magique 0xCAB6) :
# information de graphe seulement, son absence n'est pas une anomalie
capacite=""
if interroger '\x1bU' 63 && [[ $(octet 0 2) -eq 51894 ]]; then
    capacite=$(octet 50 2)
fi

perfdata="'etiquettes_restantes'=${restantes};${seuil_warning};${seuil_critical};0;${capacite}"
resume="${restantes} étiquettes restantes${capacite:+ sur ${capacite}}, rouleau ${sku:-inconnu}"

# Anomalies bloquantes : l'étiqueteuse ne peut pas imprimer
case "$baie" in
    1|2|3|5|9|10)
        echo "CRITICAL - ${libelle} : $(libelle_baie "$baie") | ${perfdata}"; exit $CRITICAL ;;
    0|4)
        echo "UNKNOWN - ${libelle} : $(libelle_baie "$baie") | ${perfdata}"; exit $UNKNOWN ;;
esac
if [[ "$tete" -eq 1 ]]; then
    echo "CRITICAL - ${libelle} : tête d'impression en surchauffe, ${resume} | ${perfdata}"; exit $CRITICAL
fi
if [[ "$moteur" -eq 2 ]]; then
    echo "CRITICAL - ${libelle} : moteur d'impression en erreur, ${resume} | ${perfdata}"; exit $CRITICAL
fi
case "$tension" in
    3|4) echo "CRITICAL - ${libelle} : tension de la tête trop basse pour imprimer, ${resume} | ${perfdata}"; exit $CRITICAL ;;
    2)   echo "WARNING - ${libelle} : tension de la tête basse, ${resume} | ${perfdata}"; exit $WARNING ;;
esac

# Niveau du rouleau
if [[ "$restantes" -le "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${resume} | ${perfdata}"; exit $CRITICAL
elif [[ "$restantes" -le "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${resume} | ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : ${resume} | ${perfdata}"
exit $OK
