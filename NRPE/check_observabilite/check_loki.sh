#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_loki.sh
# Description : Supervise un serveur Grafana Loki : disponibilité, membres des
#               anneaux, écriture des chunks vers le stockage et journal WAL
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_loki.sh <ip> [-p <n>] [-S] [-k] [-f <n>] [-w <n>]
#               [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Loki accepte les journaux en mémoire et ne les écrit dans le stockage objet
# que plus tard. Quand cette écriture échoue, la collecte continue normalement
# et les journaux récents restent consultables : la perte n'apparaît qu'au
# redémarrage. Les compteurs d'échec sont donc suivis sur une fenêtre
# glissante.
#
# Contrôles :
#   - injoignable → CRITICAL ; /ready en erreur → CRITICAL (démarrage, anneau
#     instable)
#   - échec d'écriture de chunks vers le stockage, ou disque du WAL plein →
#     CRITICAL
#   - membre d'un anneau « Unhealthy » → WARNING
#   - panique interne rattrapée → WARNING
#   - occupation du disque portant le WAL ≥ -w / -c % (défaut 70 / 90)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_loki.sh 192.0.2.10
#
#   Fenêtre d'une heure :
#   ./check_loki.sh 192.0.2.10 -f 60
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_loki.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=3100
https=0
insecure=0
fenetre=30
wal_warning=70
wal_critical=90
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Loki (premier argument)
  -p  Port (défaut 3100)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -f  Fenêtre d'observation des compteurs, en minutes (défaut 30)
  -w  Occupation du disque du WAL avant WARNING, en % (défaut 70)
  -c  Occupation du disque du WAL avant CRITICAL, en % (défaut 90)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skf:w:c:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        f) fenetre="$OPTARG" ;;
        w) wal_warning="$OPTARG" ;;
        c) wal_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port fenetre wal_warning wal_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Loki ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_loki_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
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

# Valeurs d'une métrique par étiquette : « valeur de $2 <US> somme », une par ligne ;
# $3 : motif que les étiquettes doivent contenir
etiquettes() {
    awk -v nom="$1" -v cle="$2" -v motif="${3:-}" -v sep="$SEP" '
        index($0, nom "{") == 1 && (motif == "" || $0 ~ motif) {
            reste = $0
            sub(/^[^{ ]+\{.*\} +/, "", reste)
            split(reste, champ, " ")
            if (!match($0, "[{,]" cle "=\"[^\"]*\"")) next
            etiquette = substr($0, RSTART + length(cle) + 3, RLENGTH - length(cle) - 4)
            somme[etiquette] += champ[1]
        }
        END { for (e in somme) printf "%s%s%.10g\n", e, sep, somme[e] }' <<< "$metriques" | sort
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

appel "/ready" pret "503"
[[ "$code_http" != "200" ]] && signaler $CRITICAL "pas prêt (${pret:0:120})"
appel "/metrics" metriques
[[ "$metriques" == *loki_build_info* ]] || { echo "UNKNOWN - ${prefixe} : métriques Loki absentes de /metrics"; exit $UNKNOWN; }
version=$(grep -m1 '^loki_build_info' <<< "$metriques" | sed 's/.*,version="\([^"]*\)".*/\1/')

controler_compteur() {
    local valeur
    valeur=$(metrique "$1")
    [[ -z "$valeur" ]] && return
    hausse_de "$1" "$valeur"
    (( hausse > 0 )) && signaler "$2" "${hausse} $3 en ${fenetre} min"
}
controler_compteur loki_ingester_chunks_flush_failures_total $CRITICAL "échec(s) d'écriture de chunks vers le stockage"
controler_compteur loki_ingester_wal_disk_full_failures_total $CRITICAL "écriture(s) du WAL refusée(s), disque plein"
controler_compteur loki_panic_total $WARNING "panique(s) interne(s)"
enregistrer

while IFS="$SEP" read -r anneau nombre; do
    [[ -n "$anneau" && "$nombre" != "0" ]] && signaler $WARNING "anneau ${anneau} : ${nombre} membre(s) en mauvaise santé"
done < <(etiquettes loki_ring_members name 'state="Unhealthy"')

flux=$(metrique loki_ingester_memory_streams)
file=$(metrique loki_ingester_flush_queue_length)
wal=$(metrique loki_ingester_wal_disk_usage_percent)
if [[ -n "$wal" ]]; then
    # Loki publie une fraction (0,49 = 49 %) malgré le nom de la métrique
    wal=$(LC_ALL=C awk -v v="$wal" 'BEGIN { printf "%.1f", v * 100 }')
    comparer "$wal" "$wal_warning" "$wal_critical" "disque du WAL occupé à ${wal} %"
    mesure disque_wal "$wal" % "$wal_warning" "$wal_critical"
fi
mesure flux_en_memoire "${flux:-0}"
mesure file_ecriture "${file:-0}"
conclure "version ${version}, prêt, ${flux:-0} flux en mémoire, aucune écriture en échec"
