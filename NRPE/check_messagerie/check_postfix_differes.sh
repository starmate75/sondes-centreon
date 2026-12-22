#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_postfix_differes.sh
# Description : Analyse les courriels différés d'un serveur Postfix : âge du
#               plus ancien, motif dominant et domaines concernés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_postfix_differes.sh [-w <n>] [-c <n>] [-a <n>] [-A <n>]
#               [-g <n>] [-x <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# check_mailq_postfix.sh compte les messages en attente. Celle-ci dit pourquoi
# ils attendent : un relais qui refuse l'authentification et un destinataire en
# panne donnent la même file, pas le même travail. Postfix abandonne un
# courriel au bout de cinq jours. Version 3.1 au moins (postqueue -j).
#
# Contrôles :
#   - courriels différés ≥ -w / -c (défaut 50 / 500)
#   - plus ancien courriel ≥ -a / -A heures (défaut 4 / 24)
#   - courriels retenus (hold) ≥ -g (défaut 1) → WARNING
#   - Postfix arrêté ou file illisible → CRITICAL ou UNKNOWN selon la cause
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_postfix_differes]=/usr/lib/nagios/plugins/check_postfix_differes.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

differes_warning=50
differes_critical=500
age_warning=4
age_critical=24
retenus=1
exclusion=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Courriels différés avant WARNING (défaut 50)
  -c  Courriels différés avant CRITICAL (défaut 500)
  -a  Âge du plus ancien courriel avant WARNING, en heures (défaut 4)
  -A  Âge du plus ancien courriel avant CRITICAL, en heures (défaut 24)
  -g  Courriels retenus (hold) avant WARNING (défaut 1)
  -x  Expression régulière des expéditeurs à ignorer (exemple :
      ^MAILER-DAEMON\$)
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "w:c:a:A:g:x:t:h" opt; do
    case $opt in
        w) differes_warning="$OPTARG" ;;
        c) differes_critical="$OPTARG" ;;
        a) age_warning="$OPTARG" ;;
        A) age_critical="$OPTARG" ;;
        g) retenus="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in differes_warning differes_critical age_warning age_critical retenus delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in postqueue jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Postfix différés"
etat=$OK
problemes=()
perfdata=""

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

sortie=$(timeout "$delai" postqueue -j 2>&1)
retour=$?
(( retour == 124 )) && { echo "UNKNOWN - ${prefixe} : aucune réponse en ${delai} s"; exit $UNKNOWN; }
if (( retour != 0 )) || [[ -n "$sortie" && "$sortie" != "{"* ]]; then
    case $sortie in
        *"mail system is down"*|*"onnect to the Postfix"*|*"queue report unavailable"*) echo "CRITICAL - ${prefixe} : Postfix est arrêté"; exit $CRITICAL ;;
        *) echo "UNKNOWN - ${prefixe} : file illisible ($(head -1 <<< "$sortie" | tr '|' '/' | cut -c1-140))"; exit $UNKNOWN ;;
    esac
fi
IFS="$SEP" read -r differes retenus_nb actifs plus_ancien motif nb_motif domaines < <(jq -rs --arg x "$exclusion" 'map(select($x == "" or (.sender | test($x) | not))) as $t
    | [$t[] | select(.queue_name == "deferred")] as $d
    | ([$d[] | .recipients[]? | select(.delay_reason) | .delay_reason | gsub("\n"; " ") | gsub("\\[[0-9a-fA-F.:]+\\]"; "")] | group_by(.) | map([length, .[0]]) | sort_by(-.[0]) | .[0] // [0, ""]) as $m
    | [($d | length), ([$t[] | select(.queue_name == "hold")] | length), ([$t[] | select(.queue_name == "active" or .queue_name == "incoming")] | length),
       ([$t[] | select(.queue_name != "hold") | .arrival_time] | min // 0), ($m[1] | .[0:140]), $m[0],
       ([$d[] | .recipients[]?.address | split("@")[-1]] | group_by(.) | map([length, .[0]]) | sort_by(-.[0]) | .[:3] | map("\(.[1]) \(.[0])") | join(", "))]
    | map(tostring) | join("\u001f")' <<< "$sortie")
age=0
(( plus_ancien > 0 )) && age=$(( $(date +%s) - plus_ancien ))
detail=""
[[ -n "$motif" ]] && detail=" ; motif dominant (${nb_motif}) : ${motif} ; domaines : ${domaines}"
if (( differes >= ${differes_warning%.*} )); then comparer "$differes" "$differes_warning" "$differes_critical" "${differes} courriels différés"; fi
heures=$((age / 3600))
if (( heures >= ${age_critical%.*} )); then signaler $CRITICAL "le plus ancien courriel attend depuis $(duree "$age")"
elif (( heures >= ${age_warning%.*} )); then signaler $WARNING "le plus ancien courriel attend depuis $(duree "$age")"; fi
(( etat != OK )) && [[ -n "$detail" ]] && problemes[0]+="$detail"
comparer "$retenus_nb" "$retenus" "" "${retenus_nb} courriel(s) retenu(s) (hold)"
mesure differes "$differes" "" "$differes_warning" "$differes_critical"
mesure plus_ancien "$age" s "$((${age_warning%.*} * 3600))" "$((${age_critical%.*} * 3600))"
mesure retenus "$retenus_nb" "" "$retenus"
mesure en_cours "$actifs"
conclure "${differes} courriel(s) différé(s), ${actifs} en cours d'envoi, le plus ancien depuis $(duree "$age")"
