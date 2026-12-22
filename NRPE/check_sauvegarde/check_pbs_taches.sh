#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_pbs_taches.sh
# Description : Relève les tâches en échec d'un Proxmox Backup Server
#               (sauvegarde, synchronisation, vérification, élagage) et les
#               travaux planifiés qui ne passent plus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_pbs_taches.sh <ip> [-p <n>] [-H] [-k] [-f <n>] [-w <n>]
#               [-c <n>] [-E <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une synchronisation hors site en échec ne gêne personne : les sauvegardes
# locales continuent. La sonde relève aussi les travaux planifiés dont l'heure
# est passée depuis longtemps, ce qui arrive quand le service de planification
# est figé.
#
# Contrôles :
#   - tâches en échec sur -f heures (défaut 24) ≥ -w / -c (défaut 1 / 10), avec
#     leur message
#   - travail planifié (vérification, élagage, synchronisation) dont le dernier
#     passage a échoué → WARNING
#   - travail dont l'heure prévue est dépassée de plus d'une heure → CRITICAL
#   - service proxmox-backup arrêté → CRITICAL
#
# Fichier d'identifiants (-C, défaut /etc/centreon/pbs_credentials.conf) :
# Jeton d'API avec le rôle Audit sur /, donné au compte ET au jeton :
#   PBS_JETON="sonde@pbs!centreon:<secret>"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_pbs_taches.sh 192.0.2.10
#
#   Ignorer les connexions à la console :
#   ./check_pbs_taches.sh 192.0.2.10 -E '^(termproxy|aptupdate)'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_pbs_taches.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8007
https=1
insecure=0
fenetre_h=24
seuil_warning=1
seuil_critical=10
exclusion=""
fichier_creds="/etc/centreon/pbs_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Tâches PBS (premier argument)
  -p  Port (défaut 8007)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -f  Période examinée, en heures (défaut 24)
  -w  Tâches en échec avant WARNING (défaut 1)
  -c  Tâches en échec avant CRITICAL (défaut 10)
  -E  Expression régulière des tâches à ignorer, « genre objet »
  -C  Fichier d'identifiants (défaut /etc/centreon/pbs_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkf:w:c:E:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        f) fenetre_h="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port fenetre_h seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi
[[ -n "${PBS_JETON:-}" ]] || { echo "UNKNOWN - PBS_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Tâches PBS ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Ajoute un en-tête HTTP à la configuration curl : le secret n'apparaît jamais
# dans la liste des processus
entete_curl() {
    local texte=${1//\\/\\\\}
    printf 'header = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
}

# Interroge une route et range le corps dans la variable nommée $2 ; code HTTP
# dans code_http. Appelée hors sous-shell pour que ses exit terminent la sonde.
# $3 : codes HTTP tolérés en plus de 200 ; ensuite : arguments curl
appel() {
    local contenu_appel retour_appel reste_appel=$((BUDGET - SECONDS))
    (( reste_appel < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    (( reste_appel > delai )) && reste_appel=$delai
    contenu_appel=$(curl -s -S --max-time "$reste_appel" "${options_curl[@]}" -w '\n%{http_code}' "${@:4}" "${base_url}$1" 2>&1)
    retour_appel=$?
    if (( retour_appel != 0 )); then
        echo "CRITICAL - ${prefixe} : injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $CRITICAL
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), identifiants à vérifier"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, port, chemin ou version à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $CRITICAL ;;
    esac
}

# Comme appel, mais exige une réponse JSON
appel_json() {
    appel "$@"
    jq -e 'type' <<< "${!2}" >/dev/null 2>&1 && return 0
    echo "UNKNOWN - ${prefixe} : réponse illisible sur ${1%%\?*} (JSON attendu)"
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
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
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

entete_curl "Authorization: PBSAPIToken=${PBS_JETON}"

depuis=$(LC_ALL=C awk -v m="$(date +%s)" -v f="$fenetre_h" 'BEGIN { printf "%d", m - f * 3600 }')
appel_json "/api2/json/nodes/localhost/tasks?limit=1000&since=${depuis}" taches
jq -e '.data | type == "array"' <<< "$taches" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : liste des tâches illisible"; exit $UNKNOWN; }
total=$(jq '.data | length' <<< "$taches"); encours=$(jq '[.data[] | select(.endtime == null)] | length' <<< "$taches")
echecs=$(jq -r '.data[] | select(.endtime != null and .status != "OK" and ((.status // "") | startswith("WARNINGS") | not)) | .worker_type + " " + (.worker_id // "") + "\u001f" + (.status // "inconnu")' <<< "$taches")
[[ -n "$exclusion" ]] && echecs=$(awk -F "$SEP" -v e="$exclusion" '$1 !~ e' <<< "$echecs")
nombre=$(grep -c . <<< "$echecs")
detail=$(sort <<< "$echecs" | uniq -c | sort -rn | head -n 3 | sed -E "s/^ *([0-9]+) ([^${SEP}]*)${SEP}(.{0,80}).*/\2 ×\1 (\3)/" | paste -sd'~' | sed 's/~/, /g')
comparer "$nombre" "$seuil_warning" "$seuil_critical" "${nombre} tâche(s) en échec en ${fenetre_h} h : ${detail}"
travaux=0; maintenant=$(date +%s)
for genre in verify prune sync; do
    appel_json "/api2/json/admin/${genre}" planifies
    case $genre in verify) libelle="vérification" ;; prune) libelle="élagage" ;; *) libelle="synchronisation" ;; esac
    while IFS="$SEP" read -r nom prochain situation; do
        [[ -z "$nom" ]] && continue
        [[ -n "$exclusion" && "${genre} ${nom}" =~ $exclusion ]] && continue
        travaux=$((travaux + 1))
        [[ -n "$situation" && "$situation" != "OK" && "$situation" != WARNINGS* ]] && signaler $WARNING "${libelle} ${nom} : dernier passage en échec (${situation:0:80})"
        (( prochain > 0 && maintenant - prochain > 3600 )) && signaler $CRITICAL "${libelle} ${nom} : attendue depuis $(duree $((maintenant - prochain)))"
    done < <(jq -r '.data[] | select(.disable != true) | [.id + " sur " + .store, (."next-run" // 0), (."last-run-state" // "")] | map(tostring) | join("\u001f")' <<< "$planifies")
    wait $! || lecture_ratee
done
appel_json '/api2/json/nodes/localhost/services' services
while IFS= read -r s; do [[ -n "$s" ]] && signaler $CRITICAL "service ${s} arrêté"; done < <(jq -r '.data[] | select(.name | startswith("proxmox-backup")) | select(.state != "running") | .name' <<< "$services")
mesure taches "$total"
mesure taches_en_echec "$nombre" "" "$seuil_warning" "$seuil_critical"
mesure taches_en_cours "$encours"
mesure travaux_planifies "$travaux"
conclure "${total} tâche(s) en ${fenetre_h} h sans échec, ${encours} en cours, ${travaux} travail(aux) planifié(s)"
