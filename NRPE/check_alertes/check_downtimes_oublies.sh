#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_downtimes_oublies.sh
# Description : Repère les arrêts programmés Centreon trop longs, ou posés sur
#               une ressource revenue à la normale depuis longtemps
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_downtimes_oublies.sh [-j <n>] [-o <n>] [-w <n>]
#               [-c <n>] [-E <valeur>] [-f <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un arrêt programmé « pour la semaine » et jamais retiré rend la ressource
# muette : elle peut tomber sans que personne soit prévenu. C'est l'oubli le
# plus discret d'une supervision.
#
# Droits : sudo sur le central (compte root de la base, par la prise locale),
# ou un compte en lecture seule sur centreon et centreon_storage donné par -f
#
# Contrôles :
#   - Arrêt en cours prévu pour durer plus de -j jours → WARNING
#   - Ressource à l'état normal depuis plus de -o heures alors que l'arrêt
#     court toujours → WARNING
#   - Nombre d'arrêts en cours
#   - Base injoignable → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveurs saisonniers mis de côté :
#   ./check_downtimes_oublies.sh -E '^saison-'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_downtimes_oublies]=/usr/bin/sudo /usr/lib/nagios/plugins/check_downtimes_oublies.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

jours_max=30
heures_ok=72
nombre_warn=50
nombre_crit=""
exclusion=""
fichier_client=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -j  Durée totale d'un arrêt en jours, WARNING (défaut 30)
  -o  Heures passées à l'état normal pendant l'arrêt, WARNING (défaut 72)
  -w  Arrêts en cours, WARNING (défaut 50)
  -c  Arrêts en cours, CRITICAL (défaut : aucun)
  -E  Expression régulière des arrêts à ignorer, « hôte/service »
  -f  Fichier d'options du client MariaDB, section [client] (défaut : root par
      la prise locale)
  -t  Délai maximum par requête en secondes (défaut 20)
AIDE
}

while getopts "j:o:w:c:E:f:t:h" opt; do
    case $opt in
        j) jours_max="$OPTARG" ;;
        o) heures_ok="$OPTARG" ;;
        w) nombre_warn="$OPTARG" ;;
        c) nombre_crit="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        f) fichier_client="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in jours_max heures_ok nombre_warn nombre_crit delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v timeout >/dev/null 2>&1 || { echo "UNKNOWN - timeout introuvable"; exit $UNKNOWN; }

prefixe="Arrêts programmés"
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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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
filtre=""
[[ -n "$exclusion" ]] && filtre="AND CONCAT(IF(d.service_id > 0, r.parent_name, r.name), '/', IF(d.service_id > 0, r.name, '')) NOT REGEXP '${exclusion}'"
lire_base lignes "SELECT IF(d.service_id > 0, CONCAT(r.parent_name, '/', r.name), r.name), d.author, d.end_time - d.start_time, UNIX_TIMESTAMP() - d.start_time,
        IF(r.status = 0, UNIX_TIMESTAMP() - GREATEST(r.last_status_change, d.start_time), 0), FROM_UNIXTIME(d.end_time, '%d/%m/%Y')
    FROM centreon_storage.downtimes d
    JOIN centreon_storage.resources r ON r.enabled = 1 AND ((d.service_id > 0 AND r.type = 0 AND r.id = d.service_id AND r.parent_id = d.host_id) OR (IFNULL(d.service_id, 0) = 0 AND r.type = 1 AND r.id = d.host_id))
    WHERE d.started = 1 AND d.cancelled = 0 AND IFNULL(d.actual_end_time, 0) = 0 AND d.end_time > UNIX_TIMESTAMP() ${filtre}
    GROUP BY d.host_id, d.service_id, d.start_time, d.end_time ORDER BY 3 DESC;"
total=0; oublies=0
while IFS="$SEP" read -r nom auteur prevue _ normale fin; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    if [[ -n "$jours_max" ]] && (( prevue > ${jours_max%.*} * 86400 )); then
        oublies=$((oublies + 1))
        signaler $WARNING "${nom} : arrêt de $(duree "$prevue") posé par ${auteur}, jusqu'au ${fin}"
    elif [[ -n "$heures_ok" ]] && (( normale > ${heures_ok%.*} * 3600 )); then
        oublies=$((oublies + 1))
        signaler $WARNING "${nom} : à l'état normal depuis $(duree "$normale") et toujours muet jusqu'au ${fin}"
    fi
done <<< "$lignes"
comparer "$total" "$nombre_warn" "$nombre_crit" "${total} arrêts programmés en cours"
mesure arrets_en_cours "$total" "" "$nombre_warn" "$nombre_crit"
mesure arrets_oublies "$oublies"
conclure "${total} arrêt(s) programmé(s) en cours, aucun oublié"
