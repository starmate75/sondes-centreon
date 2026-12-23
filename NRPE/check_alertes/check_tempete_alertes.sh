#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_tempete_alertes.sh
# Description : Détecte une tempête d'alertes Centreon : trop de notifications
#               en peu de temps, et l'hôte qui les provoque
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_tempete_alertes.sh [-m <n>] [-w <n>] [-c <n>] [-s <n>]
#               [-E <valeur>] [-f <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Au-delà de quelques dizaines d'alertes par demi-heure, plus personne ne les
# lit et la vraie panne passe inaperçue. La sonde compte les alertes, pas les
# courriels : un même événement envoyé à cinq contacts compte pour un.
#
# Droits : sudo sur le central (compte root de la base, par la prise locale),
# ou un compte en lecture seule sur centreon et centreon_storage donné par -f
#
# Contrôles :
#   - Alertes notifiées dans la durée observée → WARNING ou CRITICAL selon les
#     seuils
#   - Un seul hôte provoque l'essentiel des alertes → il est nommé, c'est par
#     lui qu'il faut commencer
#   - Base injoignable → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Grand parc, seuils plus hauts :
#   ./check_tempete_alertes.sh -m 15 -w 150 -c 500
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_tempete_alertes]=/usr/bin/sudo /usr/lib/nagios/plugins/check_tempete_alertes.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

minutes=30
notif_warn=30
notif_crit=100
part_hote=50
exclusion=""
fichier_client=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Durée observée en minutes (défaut 30)
  -w  Alertes notifiées dans cette durée, WARNING (défaut 30)
  -c  Alertes notifiées dans cette durée, CRITICAL (défaut 100)
  -s  Part d'un seul hôte en %, à partir de laquelle il est nommé (défaut 50)
  -E  Expression régulière des alertes à ignorer, « hôte/service »
  -f  Fichier d'options du client MariaDB, section [client] (défaut : root par
      la prise locale)
  -t  Délai maximum par requête en secondes (défaut 20)
AIDE
}

while getopts "m:w:c:s:E:f:t:h" opt; do
    case $opt in
        m) minutes="$OPTARG" ;;
        w) notif_warn="$OPTARG" ;;
        c) notif_crit="$OPTARG" ;;
        s) part_hote="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        f) fichier_client="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in minutes notif_warn notif_crit part_hote delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v timeout >/dev/null 2>&1 || { echo "UNKNOWN - timeout introuvable"; exit $UNKNOWN; }

prefixe="Tempête d'alertes"
client_base=mariadb
command -v mariadb >/dev/null 2>&1 || client_base=mysql
command -v "$client_base" >/dev/null 2>&1 || { echo "UNKNOWN - mariadb et mysql introuvables"; exit $UNKNOWN; }
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Interroge la base Centreon et range le résultat dans la variable nommée $1,
# champs séparés par SEP. Appelée hors sous-shell pour que ses exit terminent la sonde
lire_base() {
    local lignes_lues retour_lu
    local -a options_base=(--batch --skip-column-names --default-character-set=utf8mb4 --connect-timeout=5)
    [[ -n "$fichier_client" ]] && options_base=("--defaults-extra-file=${fichier_client}" "${options_base[@]}")
    lignes_lues=$(timeout "$delai" "$client_base" "${options_base[@]}" <<< "$2" 2>&1)
    retour_lu=$?
    (( retour_lu == 124 )) && { echo "UNKNOWN - ${prefixe} : base Centreon sans réponse en ${delai} s"; exit $UNKNOWN; }
    if (( retour_lu != 0 )); then
        lignes_lues=$(tail -1 <<< "$lignes_lues" | tr '|' '/' | cut -c1-150)
        case $lignes_lues in
            *"ccess denied"*) echo "UNKNOWN - ${prefixe} : accès à la base refusé à $(id -un) (sudo, ou compte par -f)"; exit $UNKNOWN ;;
            *"an't connect"*) echo "CRITICAL - ${prefixe} : base Centreon injoignable (${lignes_lues})"; exit $CRITICAL ;;
        esac
        echo "UNKNOWN - ${prefixe} : requête refusée (${lignes_lues})"
        exit $UNKNOWN
    fi
    printf -v "$1" '%s' "${lignes_lues//$'\t'/$SEP}"
}

# Un motif refusé par la base ferait échouer la requête : il est limité aux
# caractères qui ne peuvent pas sortir de la chaîne SQL
verifier_motif() {
    [[ "$1" != *[\'\"\;\\]* ]] && return
    echo "UNKNOWN - Motif refusé (guillemet, apostrophe, point-virgule ou antislash) : $1"
    exit $UNKNOWN
}

# Part de $1 dans $2, en pourcentage à une décimale
pourcent() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", (b > 0) ? a * 100 / b : 0 }'
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING. Les CRITICAL passent en tête de la sortie, qui
# n'affiche que les dix premiers problèmes
signaler() {
    local -a gravites=(0 1 3 2)
    (( gravites[$1] > gravites[etat] )) && etat=$1
    if (( $1 == CRITICAL )); then
        problemes=("${problemes[@]:0:critiques_vus}" "$2" "${problemes[@]:critiques_vus}")
        critiques_vus=$((critiques_vus + 1))
    else
        problemes+=("$2")
    fi
}

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets (emoji) sont retirés : la base Centreon
# en utf8mb3 refuserait la sortie entière
conclure() {
    local -a noms=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

verifier_motif "$exclusion"
minutes=${minutes%.*}
filtre=""
[[ -n "$exclusion" ]] && filtre="AND CONCAT(host_name, '/', IFNULL(service_description, '')) NOT REGEXP '${exclusion}'"
# msg_type 2 et 3 : notifications de service et d'hôte, une ligne par contact
lire_base lignes "SELECT host_name, COUNT(DISTINCT IFNULL(service_description, ''), ctime), COUNT(*), COUNT(DISTINCT notification_contact)
    FROM centreon_storage.logs
    WHERE ctime >= UNIX_TIMESTAMP() - ${minutes} * 60 AND msg_type IN (2, 3) ${filtre}
    GROUP BY host_name ORDER BY 2 DESC;"
total=0; envois=0; hotes=0; premier=""; premier_nombre=0
while IFS="$SEP" read -r hote_vu nombre envois_vus _; do
    [[ -z "$hote_vu" ]] && continue
    (( hotes == 0 )) && { premier=$hote_vu; premier_nombre=$nombre; }
    hotes=$((hotes + 1)); total=$((total + nombre)); envois=$((envois + envois_vus))
done <<< "$lignes"
origine=""
if (( total > 0 )); then
    part=$(pourcent "$premier_nombre" "$total")
    if (( ${part%.*} >= ${part_hote%.*} )); then origine=", dont ${premier_nombre} pour ${premier}"
    else origine=" sur ${hotes} hôtes"; fi
fi
comparer "$total" "$notif_warn" "$notif_crit" "${total} alertes notifiées en ${minutes} min${origine}"
mesure alertes "$total" "" "$notif_warn" "$notif_crit"
mesure envois "$envois"
mesure hotes "$hotes"
conclure "${total} alerte(s) notifiée(s) en ${minutes} min${origine}, ${envois} envoi(s)"
