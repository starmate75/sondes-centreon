#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_otel_collector.sh
# Description : Supervise un collecteur OpenTelemetry par ses métriques
#               internes : envois en échec par exporteur, files d'attente et
#               données refusées à l'entrée
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_otel_collector.sh <ip> [-p <n>] [-S] [-k] [-f <n>]
#               [-w <n>] [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un collecteur dont la destination ne répond plus reste « healthy » : il
# réessaie, remplit sa file, puis jette. La sonde lit donc sa télémétrie
# interne, que le collecteur doit exposer au format Prometheus
# (service.telemetry.metrics, port 8888) sur une adresse joignable par le
# poller.
#
# Contrôles :
#   - injoignable → CRITICAL
#   - envois en échec définitif sur la fenêtre → CRITICAL, par exporteur
#     (traces, métriques, journaux)
#   - données refusées par un récepteur sur la fenêtre → WARNING
#   - file d'envoi remplie à ≥ -w / -c % (défaut 50 / 80)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_otel_collector.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_otel_collector.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8888
https=0
insecure=0
fenetre=15
file_warning=50
file_critical=80
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur OpenTelemetry Collector (premier argument)
  -p  Port (défaut 8888)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -f  Fenêtre d'observation des compteurs, en minutes (défaut 15)
  -w  Remplissage d'une file d'envoi avant WARNING, en % (défaut 50)
  -c  Remplissage d'une file d'envoi avant CRITICAL, en % (défaut 80)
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
        w) file_warning="$OPTARG" ;;
        c) file_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port fenetre file_warning file_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="OpenTelemetry Collector ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_otel_collector_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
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

appel "/metrics" metriques
[[ "$metriques" == *otelcol_* ]] || { echo "UNKNOWN - ${prefixe} : métriques otelcol_* absentes de /metrics"; exit $UNKNOWN; }
# Selon la version, les compteurs portent ou non le suffixe _total
metriques=$(sed -E 's/^(otelcol_[a-z_]+)_total([{ ])/\1\2/' <<< "$metriques")

# Suit un compteur par étiquette et signale chaque hausse
controler() {
    local niveau=$1 nom=$2 cle=$3 texte=$4 element nombre
    while IFS="$SEP" read -r element nombre; do
        [[ -z "$element" ]] && continue
        hausse_de "${nom}_${element}" "$nombre"
        (( hausse > 0 )) && signaler "$niveau" "${element} : ${hausse} ${texte} en ${fenetre} min"
        cumul=$((cumul + hausse))
    done < <(etiquettes "$nom" "$cle")
}
cumul=0
controler $CRITICAL otelcol_exporter_send_failed_spans exporter "span(s) perdu(s)"
controler $CRITICAL otelcol_exporter_send_failed_metric_points exporter "point(s) de métrique perdu(s)"
controler $CRITICAL otelcol_exporter_send_failed_log_records exporter "ligne(s) de journal perdue(s)"
controler $CRITICAL otelcol_exporter_enqueue_failed_spans exporter "span(s) refusé(s), file pleine"
controler $CRITICAL otelcol_exporter_enqueue_failed_metric_points exporter "point(s) de métrique refusé(s), file pleine"
controler $CRITICAL otelcol_exporter_enqueue_failed_log_records exporter "ligne(s) de journal refusée(s), file pleine"
perdus=$cumul
cumul=0
controler $WARNING otelcol_receiver_refused_spans receiver "span(s) refusé(s) à l'entrée"
controler $WARNING otelcol_receiver_refused_metric_points receiver "point(s) de métrique refusé(s) à l'entrée"
controler $WARNING otelcol_receiver_refused_log_records receiver "ligne(s) de journal refusée(s) à l'entrée"
refuses=$cumul
enregistrer

pire=0; exporteurs=0
while IFS="$SEP" read -r exporteur capacite; do
    [[ -z "$exporteur" || "$capacite" == "0" ]] && continue
    exporteurs=$((exporteurs + 1))
    taille=$(etiquettes otelcol_exporter_queue_size exporter "exporter=\"${exporteur}\"" | cut -d"$SEP" -f2)
    taux=$(LC_ALL=C awk -v t="${taille:-0}" -v c="$capacite" 'BEGIN { printf "%.0f", t * 100 / c }')
    (( taux > pire )) && pire=$taux
    comparer "$taux" "$file_warning" "$file_critical" "file de ${exporteur} remplie à ${taux} %"
done < <(etiquettes otelcol_exporter_queue_capacity exporter)

mesure donnees_perdues "$perdus" "" "" 1
mesure donnees_refusees "$refuses" "" 1
mesure file_la_plus_remplie "$pire" % "$file_warning" "$file_critical"
conclure "aucune donnée perdue ni refusée en ${fenetre} min, ${exporteurs} file(s) d'envoi, la plus remplie à ${pire} %"
