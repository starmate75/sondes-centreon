#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_logstash.sh
# Description : Supervise un serveur Logstash et ses pipelines : débit de
#               sortie, files persistantes, rechargements refusés, file des
#               messages en échec et mémoire
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_logstash.sh <ip> [-p <n>] [-S] [-k] [-w <n>] [-c <n>]
#               [-f <n>] [-m <n>] [-x <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Logstash se déclare en bonne santé tant que le processus tourne. Un pipeline
# dont la sortie est injoignable continue de recevoir, garde tout en file, puis
# bloque ses entrées et donc les agents en amont. Le signe avant-coureur : des
# événements qui entrent et plus rien qui sort.
#
# Contrôles :
#   - injoignable (API de supervision, port 9600) → CRITICAL
#   - pipeline qui reçoit mais n'émet plus rien sur la fenêtre → CRITICAL (sauf
#     si ses filtres jettent tout)
#   - file persistante remplie à ≥ -w / -c % (défaut 70 / 90)
#   - dernier rechargement d'un pipeline refusé → WARNING
#   - nouveaux messages dans la file d'échec (dead letter queue) → WARNING
#   - tas Java ≥ -m % (défaut 85) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_logstash.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_logstash.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=9600
https=0
insecure=0
file_warning=70
file_critical=90
fenetre=15
tas_warning=85
exclusion=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Logstash (premier argument)
  -p  Port (défaut 9600)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Remplissage d'une file persistante avant WARNING, en % (défaut 70)
  -c  Remplissage d'une file persistante avant CRITICAL, en % (défaut 90)
  -f  Fenêtre d'observation des événements, en minutes (défaut 15)
  -m  Occupation du tas Java avant WARNING, en % (défaut 85)
  -x  Expression régulière des pipelines à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:f:m:x:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) file_warning="$OPTARG" ;;
        c) file_critical="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        m) tas_warning="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port file_warning file_critical fenetre tas_warning delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Logstash ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_logstash_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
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

appel_json "/_node/stats" reponse
jq -e '.pipelines | type == "object"' <<< "$reponse" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : aucun pipeline dans la réponse"; exit $UNKNOWN; }
premier=$(head -1 "$fichier_etat" 2>/dev/null | cut -d"$SEP" -f1)
recul=$((maintenant - ${premier:-$maintenant}))
total=0; pire=0; sortis=0
while IFS="$SEP" read -r nom entres emis filtres remis file maximum refus_quand reussi_quand refus_texte echecs; do
    [[ -z "$nom" || "$nom" == .* ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    hausse_de "entres_${nom}" "$entres"; recus=$hausse
    hausse_de "emis_${nom}" "$emis"; envoyes=$hausse
    sortis=$((sortis + envoyes))
    hausse_de "filtres_${nom}" "$filtres"; traites=$hausse
    hausse_de "remis_${nom}" "$remis"
    # Un filtre drop peut tout jeter, à dessein : des événements filtrés, rien
    # de remis aux sorties. Une sortie bloquée arrête aussi les filtres
    (( traites > 0 && hausse == 0 )) && recus=0
    # Cinq minutes de recul : un événement à peine reçu n'est pas encore sorti
    (( recus > 0 && envoyes == 0 && recul >= 300 )) && signaler $CRITICAL "pipeline ${nom} : ${recus} événement(s) reçu(s), aucun émis en ${fenetre} min"
    if (( maximum > 0 )); then
        taux=$((file * 100 / maximum))
        (( taux > pire )) && pire=$taux
        comparer "$taux" "$file_warning" "$file_critical" "pipeline ${nom} : file remplie à ${taux} %"
    fi
    # Horodatages ISO de même forme : l'ordre alphabétique est l'ordre du temps
    [[ -n "$refus_quand" && "$refus_quand" > "$reussi_quand" ]] && signaler $WARNING "pipeline ${nom} : dernière configuration refusée (${refus_texte})"
    hausse_de "echecs_${nom}" "$echecs"
    (( hausse > 0 )) && signaler $WARNING "pipeline ${nom} : $(octets "$hausse") de messages en échec en plus"
done < <(jq -r '.pipelines | to_entries[] | [.key, .value.events.in // 0, .value.events.out // 0,
        .value.events.filtered // 0, ([.value.plugins.outputs[]?.events.in // 0] | add // 0),
        (if .value.queue.type == "persisted" then .value.queue.queue_size_in_bytes // 0 else 0 end),
        (if .value.queue.type == "persisted" then .value.queue.max_queue_size_in_bytes // 0 else 0 end),
        .value.reloads.last_failure_timestamp // "", .value.reloads.last_success_timestamp // "",
        (.value.reloads.last_error.message // "" | .[0:120] | gsub("\n"; " ")),
        .value.dead_letter_queue.queue_size_in_bytes // 0] | map(tostring) | join("\u001f")' <<< "$reponse")
enregistrer
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun pipeline à contrôler"; exit $UNKNOWN; }

version=$(jq -r '.version // "?"' <<< "$reponse")
tas=$(jq -r '.jvm.mem.heap_used_percent // 0' <<< "$reponse")
comparer "$tas" "$tas_warning" "" "tas Java à ${tas} %"
mesure pipelines "$total"
mesure evenements_emis "$sortis"
mesure file_la_plus_remplie "$pire" % "$file_warning" "$file_critical"
mesure tas "$tas" % "$tas_warning"
conclure "version ${version}, ${total} pipeline(s), ${sortis} événement(s) émis en ${fenetre} min, tas à ${tas} %"
