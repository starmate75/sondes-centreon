#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_smokeping.sh
# Description : Surveille un serveur SmokePing : mesures arrêtées, pertes et
#               latence de chaque cible, lues dans ses fichiers RRD
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_smokeping.sh [-d <valeur>] [-w <n>] [-c <n>] [-l <n>]
#               [-L <n>] [-m <n>] [-i <valeur>] [-E <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# SmokePing n'alerte que par courriel, et plus du tout s'il s'arrête. Ses
# fichiers RRD portent la date du dernier relevé et la perte mesurée : de quoi
# remonter les deux dans Centreon.
#
# Contrôles :
#   - Cible sans relevé depuis -m intervalles → CRITICAL ; toutes figées →
#     SmokePing est arrêté
#   - Perte de paquets du dernier relevé, par cible
#   - Latence médiane, avec -l et -L
#   - Aucun fichier RRD → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Liens vers les agences, latence comprise :
#   ./check_smokeping.sh -i '^agences/' -l 40 -L 120
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_smokeping]=/usr/lib/nagios/plugins/check_smokeping.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

donnees=""
perte_warn=10
perte_crit=50
latence_warn=""
latence_crit=""
releves=3
inclusion=""
exclusion=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Répertoire des fichiers RRD (défaut : recherché aux emplacements
      habituels)
  -w  Paquets perdus en %, WARNING (défaut 10)
  -c  Paquets perdus en %, CRITICAL (défaut 50)
  -l  Latence médiane en ms, WARNING (défaut : seulement mesurée)
  -L  Latence médiane en ms, CRITICAL (défaut : aucun)
  -m  Relevés manqués avant de dire une cible figée (défaut 3)
  -i  Expression régulière des cibles à contrôler, « groupe/cible » (toutes par
      défaut)
  -E  Expression régulière des cibles à ignorer, « groupe/cible »
AIDE
}

while getopts "d:w:c:l:L:m:i:E:h" opt; do
    case $opt in
        d) donnees="$OPTARG" ;;
        w) perte_warn="$OPTARG" ;;
        c) perte_crit="$OPTARG" ;;
        l) latence_warn="$OPTARG" ;;
        L) latence_crit="$OPTARG" ;;
        m) releves="$OPTARG" ;;
        i) inclusion="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in perte_warn perte_crit latence_warn latence_crit releves; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v rrdtool >/dev/null 2>&1 || { echo "UNKNOWN - rrdtool introuvable"; exit $UNKNOWN; }

prefixe="SmokePing"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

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

if [[ -z "$donnees" ]]; then
    for donnees in /var/lib/smokeping /usr/local/smokeping/data /opt/smokeping/data /data; do
        [[ -n "$(find "$donnees" -name '*.rrd' -print -quit 2>/dev/null)" ]] && break
    done
fi
[[ -d "$donnees" && -r "$donnees" ]] || { echo "UNKNOWN - ${prefixe} : ${donnees} absent ou illisible par $(id -un)"; exit $UNKNOWN; }
total=0; figees=0; maintenant=$(date +%s)
while IFS= read -r fichier; do
    nom=${fichier#"${donnees%/}/"}; nom=${nom%.rrd}
    [[ -n "$inclusion" && ! "$nom" =~ $inclusion ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    # Pas, dernier relevé, nombre de paquets envoyés : tout est dans l'en-tête
    IFS="$SEP" read -r pas dernier paquets < <(rrdtool info "$fichier" 2>/dev/null | awk -v s="$SEP" '/^step = / { p = $3 } /^last_update = / { d = $3 } /^ds\[ping[0-9]+\]\.type/ { n++ } END { print p s d s n + 0 }')
    [[ "$pas" =~ ^[0-9]+$ && "$dernier" =~ ^[0-9]+$ && "$paquets" -gt 0 ]] || continue
    total=$((total + 1))
    silence=$((maintenant - dernier))
    if (( silence > ${releves%.*} * pas )); then
        figees=$((figees + 1)); (( figees <= 5 )) && noms_figees+=", ${nom} ($(duree "$silence"))"
        continue
    fi
    IFS="$SEP" read -r perdus latence < <(LC_ALL=C rrdtool lastupdate "$fichier" 2>/dev/null | awk -v s="$SEP" 'NR == 1 { for (i = 1; i <= NF; i++) rang[$i] = i + 1 } $1 ~ /^[0-9]+:$/ { p = $(rang["loss"]); m = $(rang["median"]) } END { print p s (m ~ /^[0-9.e+-]+$/ ? sprintf("%.1f", m * 1000) : "") }')
    # « U » : SmokePing n'a pas pu mesurer, la sonde qui interroge la cible est en échec
    if [[ ! "$perdus" =~ ^[0-9.e+-]+$ ]]; then signaler $WARNING "${nom} : aucune mesure au dernier relevé"; continue; fi
    perte=$(LC_ALL=C awk -v p="$perdus" -v n="$paquets" 'BEGIN { printf "%.0f", p * 100 / n }')
    if (( perte >= 100 )); then signaler $CRITICAL "${nom} ne répond plus"
    else comparer "$perte" "$perte_warn" "$perte_crit" "${nom} : ${perte} % de perte"; fi
    mesure "perte_${nom}" "$perte" % "$perte_warn" "$perte_crit"
    if [[ -n "$latence" ]]; then
        comparer "$latence" "$latence_warn" "$latence_crit" "${nom} : ${latence} ms"
        mesure "latence_${nom}" "$latence" ms "$latence_warn" "$latence_crit"
    fi
done < <(find "$donnees" -name '*.rrd' 2>/dev/null | sort)
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune cible dans ${donnees}"; exit $UNKNOWN; }
if (( figees == total )); then signaler $CRITICAL "plus aucune mesure, SmokePing est arrêté (${total} cible(s) figée(s))"
elif (( figees > 0 )); then signaler $CRITICAL "${figees} cible(s) sans relevé : ${noms_figees#, }"; fi
mesure cibles "$total"
mesure cibles_figees "$figees"
conclure "${total} cible(s) mesurées, pertes sous le seuil"
