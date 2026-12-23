#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_alertes_oubliees.sh
# Description : Repère les alertes Centreon restées ouvertes sans que personne
#               les ait acquittées
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_alertes_oubliees.sh [-w <n>] [-c <n>] [-W] [-u]
#               [-E <valeur>] [-f <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une alerte ouverte depuis des jours sans acquittement dit l'une de ces deux
# choses : la panne est ignorée, ou le seuil est mauvais. Dans les deux cas,
# elle habitue l'œil au rouge.
#
# Droits : sudo sur le central (compte root de la base, par la prise locale),
# ou un compte en lecture seule sur centreon et centreon_storage donné par -f
#
# Contrôles :
#   - Service CRITICAL ou hôte arrêté, confirmé, sans acquittement ni arrêt
#     programmé, plus vieux que les seuils
#   - Service dont l'hôte est lui-même arrêté → ignoré, l'hôte compte déjà
#   - Service acquitté ou en arrêt programmé → rien
#   - Base injoignable → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Rien ne doit rester ouvert plus d'une journée, WARNING compris :
#   ./check_alertes_oubliees.sh -w 8 -c 24 -W
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_alertes_oubliees]=/usr/bin/sudo /usr/lib/nagios/plugins/check_alertes_oubliees.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

heures_warn=24
heures_crit=168
avec_warning=0
avec_inconnu=0
exclusion=""
fichier_client=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Âge d'une alerte non acquittée en heures, WARNING (défaut 24)
  -c  Âge d'une alerte non acquittée en heures, CRITICAL (défaut 168)
  -W  Compter aussi les services en WARNING
  -u  Compter aussi les services en UNKNOWN
  -E  Expression régulière des alertes à ignorer, « hôte/service »
  -f  Fichier d'options du client MariaDB, section [client] (défaut : root par
      la prise locale)
  -t  Délai maximum par requête en secondes (défaut 20)
AIDE
}

while getopts "w:c:WuE:f:t:h" opt; do
    case $opt in
        w) heures_warn="$OPTARG" ;;
        c) heures_crit="$OPTARG" ;;
        W) avec_warning=1 ;;
        u) avec_inconnu=1 ;;
        E) exclusion="$OPTARG" ;;
        f) fichier_client="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in heures_warn heures_crit delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v timeout >/dev/null 2>&1 || { echo "UNKNOWN - timeout introuvable"; exit $UNKNOWN; }

prefixe="Alertes oubliées"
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

# Quotient de $1 par $2, à une décimale
diviser() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", a / b }'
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
etats="2"
(( avec_warning == 1 )) && etats+=",1"
(( avec_inconnu == 1 )) && etats+=",3"
filtre=""
[[ -n "$exclusion" ]] && filtre="AND CONCAT(IF(r.type = 1, r.name, r.parent_name), '/', IF(r.type = 1, '', r.name)) NOT REGEXP '${exclusion}'"
lire_base lignes "SELECT IF(r.type = 1, r.name, CONCAT(r.parent_name, '/', r.name)), r.status, UNIX_TIMESTAMP() - r.last_status_change
    FROM centreon_storage.resources r
    LEFT JOIN centreon_storage.resources h ON r.type = 0 AND h.type = 1 AND h.id = r.parent_id AND h.enabled = 1
    WHERE r.enabled = 1 AND r.type IN (0, 1) AND r.status_confirmed = 1 AND r.acknowledged = 0 AND r.in_downtime = 0
      AND ((r.type = 1 AND r.status = 1) OR (r.type = 0 AND r.status IN (${etats}) AND IFNULL(h.status, 0) = 0 AND IFNULL(h.in_downtime, 0) = 0)) ${filtre}
    ORDER BY r.last_status_change;"
total=0; anciennes=0; plus_vieille=0
while IFS="$SEP" read -r nom _ age; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    (( age > plus_vieille )) && plus_vieille=$age
    avant=${#problemes[@]}
    comparer "$(diviser "$age" 3600)" "$heures_warn" "$heures_crit" "${nom} depuis $(duree "$age")"
    (( ${#problemes[@]} > avant )) && anciennes=$((anciennes + 1))
done <<< "$lignes"
# Le seuil est le même partout : inutile de le répéter à chaque alerte
problemes=("${problemes[@]% (seuil *}")
mesure alertes_oubliees "$anciennes"
mesure alertes_ouvertes "$total"
mesure plus_ancienne "$plus_vieille" s
conclure "${total} alerte(s) ouverte(s) sans acquittement, aucune plus vieille que ${heures_warn:-${heures_crit}} h"
