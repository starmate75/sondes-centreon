#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_prometheus_tsdb.sh
# Description : Supervise le stockage d'un serveur Prometheus : configuration
#               refusée, corruptions, compactions et journal WAL en échec,
#               blocs persistés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_prometheus_tsdb.sh <ip> [-p <n>] [-S] [-k] [-f <n>]
#               [-a <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Prometheus écrit un bloc toutes les deux heures. Si la compaction échoue
# (disque plein, bloc corrompu), il continue de collecter et de répondre, mais
# tout s'accumule en mémoire et dans le WAL, jusqu'à un redémarrage qui prend
# des heures ou qui perd les données.
#
# Contrôles :
#   - injoignable ou pas prêt → CRITICAL
#   - corruption, compaction, troncature du WAL ou point de contrôle en échec
#     sur la fenêtre → CRITICAL
#   - dernière configuration refusée → WARNING
#   - dernier bloc écrit il y a plus de -a heures, sur un serveur démarré
#     depuis plus longtemps → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_prometheus_tsdb.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_prometheus_tsdb.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=9090
https=0
insecure=0
fenetre=60
age=6
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Prometheus TSDB (premier argument)
  -p  Port (défaut 9090)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -f  Fenêtre d'observation des compteurs, en minutes (défaut 60)
  -a  Âge maximal du dernier bloc écrit, en heures (défaut 6 ; 0 = pas de
      contrôle)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skf:a:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        f) fenetre="$OPTARG" ;;
        a) age="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port fenetre age delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Prometheus TSDB ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_prometheus_tsdb_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
premier_releve=""
[[ -s "$fichier_etat" ]] || premier_releve="premier relevé, hausses connues au prochain passage"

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
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), authentification exigée"; exit $UNKNOWN ;;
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

# Somme d'une métrique au format Prometheus lue dans « metriques » ; $2 : motif
# que les étiquettes doivent contenir. Rend une chaîne vide si elle est absente
metrique() {
    awk -v nom="$1" -v motif="${2:-}" '
        index($0, nom) == 1 && substr($0, length(nom) + 1, 1) ~ /[{ ]/ && (motif == "" || $0 ~ motif) {
            reste = $0
            sub(/^[^{ ]+(\{.*\})? +/, "", reste)
            split(reste, champ, " ")
            somme += champ[1]; vu = 1
        }
        END { if (vu) printf "%.10g", somme }' <<< "$metriques"
}

# Hausse d'un compteur sur les « fenetre » dernières minutes, rangée dans « hausse ».
# Comparer au seul passage précédent ferait retomber l'alerte dès le contrôle
# suivant, avant même qu'elle soit confirmée. Un compteur remis à zéro par un
# redémarrage repart de sa nouvelle valeur ; un compteur qui n'existait pas au
# passage précédent compte en entier
hausse_de() {
    hausse=$(awk -F"$SEP" -v cle="$1" -v valeur="$2" -v debut=$((maintenant - fenetre * 60)) '
        $2 == cle {
            if (vu && $1 >= debut) total += ($3 >= precedent) ? $3 - precedent : $3
            precedent = $3; vu = 1
        }
        END {
            if (vu) total += (valeur >= precedent) ? valeur - precedent : valeur
            else if (NR > 0) total = valeur
            printf "%.0f", total
        }' "$fichier_etat" 2>/dev/null)
    hausse=${hausse:-0}
    releves+=("${maintenant}${SEP}$1${SEP}$2")
}

# Conserve les relevés de la fenêtre, plus le dernier qui la précède
enregistrer() {
    local provisoire
    provisoire=$(mktemp "${fichier_etat}.XXXXXX" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : écriture impossible dans $(dirname "$fichier_etat")"; exit $UNKNOWN; }
    {
        awk -F"$SEP" -v debut=$((maintenant - fenetre * 60)) '
            $1 >= debut { if ($2 in ancien) { print ancien[$2]; delete ancien[$2] } print; next }
            $1 >= debut - 604800 { ancien[$2] = $0 }
            END { for (c in ancien) print ancien[c] }' "$fichier_etat" 2>/dev/null
        (( ${#releves[@]} > 0 )) && printf '%s\n' "${releves[@]}"
    } | sort -t "$SEP" -k1,1n > "$provisoire"
    mv -f "$provisoire" "$fichier_etat"
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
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

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets (emoji) sont retirés : la base Centreon
# en utf8mb3 refuserait la sortie entière
conclure() {
    local -a noms=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1${premier_releve:+ (${premier_releve})}" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

appel "/-/ready" pret "503"
[[ "$code_http" != "200" ]] && signaler $CRITICAL "pas prêt (${pret:0:120})"
appel_json "/api/v1/status/runtimeinfo" execution "503"
demarrage=$(date -d "$(jq -r '.data.startTime // empty' <<< "$execution")" +%s 2>/dev/null)
retention=$(jq -r '.data.storageRetention // "?"' <<< "$execution")
[[ "$(jq -r '.data.reloadConfigSuccess' <<< "$execution")" == "false" ]] && signaler $WARNING "dernière configuration refusée, l'ancienne reste en service"

appel "/metrics" metriques
series=$(metrique prometheus_tsdb_head_series)
[[ -z "$series" ]] && { echo "UNKNOWN - ${prefixe} : métriques prometheus_tsdb_* absentes de /metrics"; exit $UNKNOWN; }
for couple in "prometheus_tsdb_wal_corruptions_total|corruption(s) du WAL" \
              "prometheus_tsdb_compactions_failed_total|compaction(s) en échec" \
              "prometheus_tsdb_head_truncations_failed_total|troncature(s) de la tête en échec" \
              "prometheus_tsdb_wal_truncations_failed_total|troncature(s) du WAL en échec" \
              "prometheus_tsdb_checkpoint_creations_failed_total|point(s) de contrôle en échec" \
              "prometheus_tsdb_reloads_failures_total|rechargement(s) de blocs en échec"; do
    valeur=$(metrique "${couple%%|*}")
    [[ -z "$valeur" ]] && continue
    hausse_de "${couple%%|*}" "$valeur"
    (( hausse > 0 )) && signaler $CRITICAL "${hausse} ${couple#*|} en ${fenetre} min"
done
enregistrer

# La tête commence où finit le dernier bloc persisté : son ancienneté mesure
# le retard d'écriture, sans dépendre de l'accès au disque
debut_tete=$(metrique prometheus_tsdb_head_min_time_seconds)
[[ -z "$debut_tete" ]] && debut_tete=$(LC_ALL=C awk -v m="$(metrique prometheus_tsdb_head_min_time)" 'BEGIN { printf "%.0f", m / 1000 }')
retard=$(LC_ALL=C awk -v n="$maintenant" -v d="$debut_tete" 'BEGIN { printf "%.0f", n - d }')
limite=$(LC_ALL=C awk -v a="$age" 'BEGIN { printf "%.0f", a * 3600 }')
if (( limite > 0 && retard > limite )) && [[ -n "$demarrage" ]] && (( maintenant - demarrage > 1800 )); then
    signaler $CRITICAL "$(duree "$retard") de données pas encore écrites dans un bloc (${age} h au plus)"
fi
blocs=$(metrique prometheus_tsdb_blocks_loaded)
taille=$(metrique prometheus_tsdb_storage_blocks_bytes)
mesure series "$series"
mesure blocs "${blocs:-0}"
mesure taille_blocs "${taille:-0}" B
mesure donnees_non_persistees "$retard" s "" "$( (( limite > 0 )) && echo "$limite")"
conclure "${series} séries en mémoire, ${blocs:-0} bloc(s) pour $(octets "${taille:-0}"), rétention ${retention}, aucun échec d'écriture"
