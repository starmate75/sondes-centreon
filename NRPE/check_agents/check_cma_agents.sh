#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cma_agents.sh
# Description : Surveille les agents Centreon Monitoring Agent depuis le
#               central : hôtes muets, versions en retard et certificat de
#               chaque collecteur
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_cma_agents.sh [-m <n>] [-w <n>] [-c <n>] [-j <n>]
#               [-r <n>] [-E <valeur>] [-f <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un agent déconnecté n'envoie plus rien, et ses services gardent leur dernier
# état : la machine éteinte reste verte. La sonde part donc de la
# configuration, tout hôte dont un service passe par le connecteur de l'agent,
# et cherche ceux qui se taisent.
#
# Droits : sudo sur le central (compte root de la base, par la prise locale),
# ou un compte en lecture seule sur centreon et centreon_storage donné par -f
#
# Contrôles :
#   - Hôte supervisé par l'agent sans aucun résultat depuis plus de -m minutes
#     → selon -w et -c
#   - Aucun agent connecté alors que des hôtes en dépendent → CRITICAL
#   - Agent d'une version antérieure à celle de son collecteur → WARNING
#   - Certificat du collecteur expiré → CRITICAL ; proche de sa fin → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Postes éteints la nuit :
#   ./check_cma_agents.sh -E '^poste-'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_cma_agents]=/usr/bin/sudo /usr/lib/nagios/plugins/check_cma_agents.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

minutes=15
muets_warn=1
muets_crit=""
jours_certificat=30
retard=1
exclusion=""
fichier_client=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Silence d'un hôte en minutes avant de le dire muet (défaut 15)
  -w  Hôtes muets, WARNING (défaut 1)
  -c  Hôtes muets, CRITICAL (défaut : aucun)
  -j  Jours restants du certificat d'un collecteur, WARNING (défaut 30)
  -r  Versions mineures ou majeures de retard d'un agent sur le collecteur,
      WARNING (défaut 1 ; vide : ignorer)
  -E  Expression régulière des hôtes à ignorer
  -f  Fichier d'options du client MariaDB, section [client] (défaut : root par
      la prise locale)
  -t  Délai maximum par requête en secondes (défaut 20)
AIDE
}

while getopts "m:w:c:j:r:E:f:t:h" opt; do
    case $opt in
        m) minutes="$OPTARG" ;;
        w) muets_warn="$OPTARG" ;;
        c) muets_crit="$OPTARG" ;;
        j) jours_certificat="$OPTARG" ;;
        r) retard="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        f) fichier_client="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in minutes muets_warn muets_crit jours_certificat retard delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v timeout >/dev/null 2>&1 || { echo "UNKNOWN - timeout introuvable"; exit $UNKNOWN; }

prefixe="Agents CMA"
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

# Comme comparer, pour une valeur dont la baisse est à signaler
comparer_bas() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 <= c + 0) ? 2 : (w != "" && v + 0 <= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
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
[[ -n "$exclusion" ]] && filtre="AND h.name NOT REGEXP '${exclusion}'"
# La commande résolue du moteur mène au connecteur, sans suivre les modèles
lire_base hotes "SELECT h.name, UNIX_TIMESTAMP() - MAX(IFNULL(s.last_check, 0)), COUNT(*)
    FROM centreon_storage.services s
    JOIN centreon_storage.hosts h ON h.host_id = s.host_id AND h.enabled = 1
    JOIN centreon.command k ON k.command_name = SUBSTRING_INDEX(s.check_command, '!', 1)
    JOIN centreon.connector c ON c.id = k.connector_id AND c.name LIKE '%Monitoring Agent%'
    WHERE s.enabled = 1 ${filtre} GROUP BY h.host_id ORDER BY 2 DESC;"
lire_base agents "SELECT i.name, IFNULL(i.version, ''), IFNULL(i.cma_certificate_peremption, 0), IFNULL(a.infos, '[]')
    FROM centreon_storage.instances i LEFT JOIN centreon_storage.agent_information a ON a.poller_id = i.instance_id AND a.enabled = 1
    WHERE i.deleted = 0 AND i.running = 1;"
attendus=0; muets=0
while IFS="$SEP" read -r nom silence _; do
    [[ -z "$nom" ]] && continue
    attendus=$((attendus + 1))
    (( silence > ${minutes%.*} * 60 )) || continue
    muets=$((muets + 1))
    if (( silence > 31536000 * 20 )); then noms_muets+=", ${nom} (jamais vu)"
    else noms_muets+=", ${nom} ($(duree "$silence"))"; fi
done <<< "$hotes"
(( attendus == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun hôte supervisé par le connecteur Centreon Monitoring Agent"; exit $UNKNOWN; }
connectes=0; anciens=0
while IFS="$SEP" read -r collecteur version peremption infos; do
    [[ -z "$collecteur" ]] && continue
    IFS=. read -r majeure mineure _ <<< "$version"
    [[ "$majeure" =~ ^[0-9]+$ && "$mineure" =~ ^[0-9]+$ ]] || { majeure=0; mineure=0; }
    while IFS="$SEP" read -r nombre agent_majeure agent_mineure systeme; do
        [[ -z "$nombre" ]] && continue
        connectes=$((connectes + nombre))
        # Deux versions par an : .04 et .10
        ecart=$(( (majeure - agent_majeure) * 2 + (mineure >= 10) - (agent_mineure >= 10) ))
        if [[ -n "$retard" ]] && (( majeure > 0 && ecart >= ${retard%.*} )); then
            anciens=$((anciens + nombre))
            signaler $WARNING "${nombre} agent(s) ${systeme} en ${agent_majeure}.$(printf '%02d' "$agent_mineure") pour un collecteur ${collecteur} en ${majeure}.${mineure}"
        fi
    done < <(jq -r '.[] | [.nb_agent, .agent_major, .agent_minor, ((.os // "?") + " " + (.os_version // ""))] | map(tostring) | join("\u001f")' <<< "$infos")
    wait $! || lecture_ratee
    if (( peremption > 0 )); then
        reste=$(( (peremption - $(date +%s)) / 86400 ))
        if (( reste < 0 )); then signaler $CRITICAL "certificat du collecteur ${collecteur} expiré depuis $((-reste)) j"
        else comparer_bas "$reste" "$jours_certificat" "" "certificat du collecteur ${collecteur} expirant dans ${reste} j"; fi
        mesure "certificat_${collecteur}" "$reste"
    fi
done <<< "$agents"
if (( connectes == 0 )); then signaler $CRITICAL "aucun agent connecté pour ${attendus} hôte(s) attendu(s)"
elif (( muets > 0 )); then comparer "$muets" "$muets_warn" "$muets_crit" "${muets} hôte(s) muet(s) : ${noms_muets#, }"; fi
mesure agents_connectes "$connectes"
mesure hotes_attendus "$attendus"
mesure hotes_muets "$muets" "" "$muets_warn" "$muets_crit"
mesure agents_anciens "$anciens"
conclure "${connectes} agent(s) connecté(s), ${attendus} hôte(s) supervisé(s) par l'agent, tous à jour de leurs résultats"
