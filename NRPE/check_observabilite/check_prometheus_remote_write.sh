#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_prometheus_remote_write.sh
# Description : Contrôle l'envoi des métriques de Prometheus vers un stockage
#               distant (Thanos, Mimir, VictoriaMetrics…) : retard,
#               échantillons perdus et parallélisme au maximum
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_prometheus_remote_write.sh <ip> [-p <n>] [-S] [-k]
#               [-f <n>] [-w <n>] [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'envoi distant peut échouer pendant que le Prometheus local reste complet :
# tout a l'air normal, sauf que le stockage à long terme se creuse. Au-delà de
# deux heures environ, les échantillons ont quitté le WAL et ne seront jamais
# rattrapés.
#
# Contrôles :
#   - échantillons perdus sur la fenêtre → CRITICAL, par destination
#   - retard d'une destination ≥ -w / -c secondes (défaut 120 / 600)
#   - nombre d'envois parallèles à son maximum → WARNING (la destination ne
#     suit plus)
#   - aucun envoi distant configuré → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_prometheus_remote_write.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_prometheus_remote_write.sh $HOSTADDRESS$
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
fenetre=15
retard_warning=120
retard_critical=600
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Prometheus remote write (premier argument)
  -p  Port (défaut 9090)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -f  Fenêtre d'observation des pertes, en minutes (défaut 15)
  -w  Retard d'envoi avant WARNING, en secondes (défaut 120)
  -c  Retard d'envoi avant CRITICAL, en secondes (défaut 600)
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
        w) retard_warning="$OPTARG" ;;
        c) retard_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port fenetre retard_warning retard_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Prometheus remote write ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_prometheus_remote_write_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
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
[[ "$metriques" == *prometheus_build_info* ]] || { echo "UNKNOWN - ${prefixe} : métriques Prometheus absentes de /metrics"; exit $UNKNOWN; }
recent=$(metrique prometheus_remote_storage_highest_timestamp_in_seconds)
destinations=0; pertes=0; pire=0
while IFS="$SEP" read -r nom envoye; do
    [[ -z "$nom" ]] && continue
    destinations=$((destinations + 1))
    filtre="remote_name=\"${nom}\""
    # Les versions récentes donnent l'horodatage le plus récent par destination
    reference=$(metrique prometheus_remote_storage_queue_highest_timestamp_seconds "$filtre")
    retard=$(LC_ALL=C awk -v r="${reference:-$recent}" -v e="$envoye" 'BEGIN { d = (e > 0) ? r - e : 0; printf "%.0f", d < 0 ? 0 : d }')
    (( retard > pire )) && pire=$retard
    comparer "$retard" "$retard_warning" "$retard_critical" "${nom} : $(duree "$retard") de retard"

    perdus=0
    for compteur in prometheus_remote_storage_samples_failed_total prometheus_remote_storage_samples_dropped_total; do
        # « dropped » compte aussi les séries écartées exprès par relabeling
        motif=$filtre
        [[ "$compteur" == *dropped* ]] && motif="reason=\"too_old\".*${filtre}|${filtre}.*reason=\"too_old\""
        valeur=$(metrique "$compteur" "$motif")
        [[ -z "$valeur" ]] && continue
        hausse_de "${compteur}_${nom}" "$valeur"
        perdus=$((perdus + hausse))
    done
    (( perdus > 0 )) && signaler $CRITICAL "${nom} : ${perdus} échantillon(s) perdu(s) en ${fenetre} min"
    pertes=$((pertes + perdus))

    actifs=$(metrique prometheus_remote_storage_shards "$filtre")
    maximum=$(metrique prometheus_remote_storage_shards_max "$filtre")
    [[ -n "$actifs" && "$actifs" == "$maximum" && "$maximum" != "1" ]] && signaler $WARNING "${nom} : ${actifs} envois parallèles, le maximum"
done < <(etiquettes prometheus_remote_storage_queue_highest_sent_timestamp_seconds remote_name)
enregistrer

(( destinations == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun envoi distant (remote_write) configuré"; exit $UNKNOWN; }
mesure retard "$pire" s "$retard_warning" "$retard_critical"
mesure echantillons_perdus "$pertes" "" "" 1
conclure "${destinations} destination(s) à jour (retard maximal ${pire} s), aucun échantillon perdu en ${fenetre} min"
