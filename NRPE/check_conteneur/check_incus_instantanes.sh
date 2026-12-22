#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_incus_instantanes.sh
# Description : Vérifie l'âge du dernier instantané de chaque instance Incus ou
#               LXD, et signale celles qui en accumulent trop
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_incus_instantanes.sh [-w <n>] [-c <n>] [-m <n>]
#               [-E <valeur>] [-p] [-o <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le programme snapshots.schedule d'une instance arrêtée ne se déclenche pas,
# sauf si snapshots.schedule.stopped est activé. Sans snapshots.expiry, les
# instantanés s'empilent et retiennent l'espace de tout ce qui a été effacé
# depuis.
#
# Un instantané vit dans la même réserve que l'instance : il ne remplace pas
# une sauvegarde.
#
# Droits : groupe incus-admin (lxd pour LXD), ou exécution par sudo.
#
# Contrôles :
#   - dernier instantané plus vieux que -w / -c heures (défaut 26 / 50), ou
#     aucun → CRITICAL
#   - plus de -m instantanés (défaut 50) → WARNING
#   - instances éphémères : ignorées
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Seulement les instances programmées :
#   ./check_incus_instantanes.sh -p
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_incus_instantanes]=/usr/lib/nagios/plugins/check_incus_instantanes.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

age_warning=26
age_critical=50
maximum=50
exclusion=""
programmees=0
client=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Âge du dernier instantané avant WARNING, en heures (défaut 26)
  -c  Âge du dernier instantané avant CRITICAL, en heures (défaut 50)
  -m  Instantanés d'une instance avant WARNING (défaut 50)
  -E  Expression régulière des instances à ignorer, « projet/instance »
  -p  Ne juger que les instances qui ont un programme d'instantanés
      (snapshots.schedule)
  -o  Commande à utiliser : incus ou lxc (défaut : la première trouvée)
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "w:c:m:E:po:t:h" opt; do
    case $opt in
        w) age_warning="$OPTARG" ;;
        c) age_critical="$OPTARG" ;;
        m) maximum="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        p) programmees=1 ;;
        o) client="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in age_warning age_critical maximum delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Instantanés Incus"
etat=$OK
problemes=()
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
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

if [[ -z "$client" ]]; then command -v incus >/dev/null 2>&1 && client=incus || client=lxc; fi
command -v "$client" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : ni incus ni lxc sur cette machine"; exit $UNKNOWN; }
donnees=$(timeout "$delai" "$client" list --all-projects --format json 2>&1)
if ! jq -e 'type == "array"' <<< "$donnees" >/dev/null 2>&1; then
    donnees=$(tail -1 <<< "$donnees" | tr '|' '/' | cut -c1-140)
    grep -qiE 'permission|forbidden|not authorized' <<< "$donnees" && { echo "UNKNOWN - ${prefixe} : $(id -un) n'a pas accès au démon (${donnees})"; exit $UNKNOWN; }
    echo "CRITICAL - ${prefixe} : démon injoignable (${donnees:-délai de ${delai} s dépassé})"; exit $CRITICAL
fi
total=0; instantanes=0; pire=0
while IFS="$SEP" read -r nom nombre age programme; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    (( programmees == 1 )) && [[ -z "$programme" ]] && continue
    total=$((total + 1)); instantanes=$((instantanes + nombre))
    if (( nombre == 0 )); then signaler $CRITICAL "${nom} : aucun instantané"; continue; fi
    (( age > pire )) && pire=$age
    comparer "$((age / 3600))" "$age_warning" "$age_critical" "${nom} : dernier instantané il y a $(duree "$age")"
    (( nombre > maximum )) && signaler $WARNING "${nom} : ${nombre} instantanés accumulés"
done < <(TZ=UTC jq -r '.[] | select(.ephemeral != true) | ((.expanded_config // .config // {})["snapshots.schedule"] // "") as $programme
    | ([.snapshots[]?.created_at | sub("[.][0-9]+"; "") | if endswith("Z") then fromdateiso8601 else (capture("^(?<d>.{19})(?<s>[+-])(?<h>[0-9]{2}):(?<m>[0-9]{2})$") | ((.d + "Z") | fromdateiso8601) - ((.h | tonumber) * 3600 + (.m | tonumber) * 60) * (if .s == "+" then 1 else -1 end)) end]) as $dates
    | [((.project // "default") + "/" + .name), ($dates | length), (if ($dates | length) > 0 then (now - ($dates | max) | floor) else 0 end), $programme] | map(tostring) | join("\u001f")' <<< "$donnees")
wait $! || lecture_ratee
(( total == 0 )) && conclure "aucune instance à contrôler"
mesure instances "$total"
mesure instantanes "$instantanes"
mesure age_maximal "$((pire / 3600))" "h" "$age_warning" "$age_critical"
conclure "${total} instance(s), ${instantanes} instantané(s), le plus ancien des derniers a $(duree "$pire")"
