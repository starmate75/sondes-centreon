#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_services_instables.sh
# Description : Repère les services Centreon qui changent sans cesse d'état, y
#               compris ceux dont les écarts se corrigent avant toute
#               notification
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_services_instables.sh [-m <n>] [-w <n>] [-c <n>]
#               [-E <valeur>] [-f <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un service qui passe au rouge puis revient avant la troisième vérification ne
# prévient jamais personne. Le journal du moteur garde pourtant chaque
# aller-retour : c'est là que se lisent les pannes intermittentes et les seuils
# mal placés.
#
# Droits : sudo sur le central (compte root de la base, par la prise locale),
# ou un compte en lecture seule sur centreon et centreon_storage donné par -f
#
# Contrôles :
#   - Changements d'état d'un même service ou hôte dans la durée observée
#   - Détection d'instabilité du moteur (flapping) active sur une ressource →
#     WARNING : ses notifications sont suspendues
#   - Base injoignable → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Dernière heure seulement :
#   ./check_services_instables.sh -m 1 -w 4 -c 10
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_services_instables]=/usr/bin/sudo /usr/lib/nagios/plugins/check_services_instables.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

heures=24
episodes_warn=12
episodes_crit=48
exclusion=""
fichier_client=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Durée observée en heures (défaut 24)
  -w  Changements d'état d'un même service, WARNING (défaut 12)
  -c  Changements d'état d'un même service, CRITICAL (défaut 48)
  -E  Expression régulière des services à ignorer, « hôte/service »
  -f  Fichier d'options du client MariaDB, section [client] (défaut : root par
      la prise locale)
  -t  Délai maximum par requête en secondes (défaut 20)
AIDE
}

while getopts "m:w:c:E:f:t:h" opt; do
    case $opt in
        m) heures="$OPTARG" ;;
        w) episodes_warn="$OPTARG" ;;
        c) episodes_crit="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        f) fichier_client="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in heures episodes_warn episodes_crit delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v timeout >/dev/null 2>&1 || { echo "UNKNOWN - timeout introuvable"; exit $UNKNOWN; }

prefixe="Services instables"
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

# Retient la valeur $2 de la clé $1 d'un passage à l'autre. Range dans
# « ancienne » la valeur précédente si elle a changé depuis moins de « fenetre »
# minutes, sinon une chaîne vide
changement() {
    local cle_vue valeur_vue avant_vue date_vue reste_vu
    ancienne=""
    while IFS="$SEP" read -r cle_vue valeur_vue avant_vue date_vue; do
        [[ "$cle_vue" == "$1" ]] || continue
        if [[ "$valeur_vue" != "$2" ]]; then avant_vue=$valeur_vue; date_vue=$(date +%s); fi
        [[ -n "$avant_vue" ]] && (( $(date +%s) - ${date_vue:-0} <= fenetre * 60 )) && ancienne=$avant_vue
        reste_vu="${avant_vue}${SEP}${date_vue}"
    done < <(cat "$fichier_memoire" 2>/dev/null)
    memoires+=("$1${SEP}$2${SEP}${reste_vu:-${SEP}}")
}

# Écrit les valeurs retenues par changement
memoriser() {
    local provisoire
    provisoire=$(mktemp "${fichier_memoire}.XXXXXX" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : écriture impossible dans $(dirname "$fichier_memoire")"; exit $UNKNOWN; }
    printf '%s\n' "${memoires[@]}" > "$provisoire"
    mv -f "$provisoire" "$fichier_memoire"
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
filtre=""
[[ -n "$exclusion" ]] && filtre="AND CONCAT(l.host_name, '/', IFNULL(l.service_description, '')) NOT REGEXP '${exclusion}'"
filtre_ressource=""
[[ -n "$exclusion" ]] && filtre_ressource="AND CONCAT(IF(type = 1, name, parent_name), '/', IF(type = 1, '', name)) NOT REGEXP '${exclusion}'"
# Les vérifications répétées au même état ne comptent pas : seul le changement compte
lire_base lignes "SELECT cle, SUM(status <> precedent) AS changements, SUM(type = 1 AND status <> precedent) FROM (
        SELECT CONCAT(l.host_name, IF(l.msg_type = 0, CONCAT('/', l.service_description), '')) AS cle, l.status, l.type,
               IFNULL(LAG(l.status) OVER (PARTITION BY l.host_id, l.service_id, l.msg_type ORDER BY l.ctime, l.log_id), 0) AS precedent
        FROM centreon_storage.logs l
        JOIN centreon_storage.resources r ON r.enabled = 1 AND ((l.msg_type = 0 AND r.type = 0 AND r.id = l.service_id AND r.parent_id = l.host_id) OR (l.msg_type = 1 AND r.type = 1 AND r.id = l.host_id))
        WHERE l.ctime >= UNIX_TIMESTAMP() - ${heures%.*} * 3600 AND l.msg_type IN (0, 1) ${filtre}
    ) journal GROUP BY cle HAVING changements > 0 ORDER BY changements DESC;"
lire_base suspendus "SELECT IF(type = 1, name, CONCAT(parent_name, '/', name)) FROM centreon_storage.resources WHERE enabled = 1 AND type IN (0, 1) AND flapping = 1 ${filtre_ressource};"
touches=0; instables=0; pire=0; total=0
while IFS="$SEP" read -r nom changements confirmes; do
    [[ -z "$nom" ]] && continue
    touches=$((touches + 1)); total=$((total + changements))
    (( changements > pire )) && pire=$changements
    texte="${nom} : ${changements} changements d'état"
    (( confirmes == 0 )) && texte+=", jamais confirmés donc jamais notifiés"
    avant=${#problemes[@]}
    comparer "$changements" "$episodes_warn" "$episodes_crit" "$texte"
    (( ${#problemes[@]} > avant )) && instables=$((instables + 1))
done <<< "$lignes"
problemes=("${problemes[@]% (seuil *}")
while IFS= read -r nom; do
    [[ -n "$nom" ]] && signaler $WARNING "${nom} jugé instable par le moteur, notifications suspendues"
done <<< "$suspendus"
mesure services_instables "$instables"
mesure changements "$total"
mesure pire_service "$pire" "" "$episodes_warn" "$episodes_crit"
conclure "${total} changement(s) d'état sur ${touches} service(s) en ${heures%.*} h, ${pire} au plus pour un même service"
