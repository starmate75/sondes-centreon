#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_processus_duree.sh
# Description : Signale un processus qui tourne depuis trop longtemps :
#               sauvegarde figée, script de nuit jamais terminé, rsync bloqué
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_processus_duree.sh [-p <valeur>] [-u <valeur>] [-w <n>]
#               [-c <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une sauvegarde qui n'a pas fini en vingt-quatre heures ne finira pas, et la
# suivante ne démarrera pas à cause de son verrou. Aucune erreur n'est écrite,
# puisque rien n'a échoué.
#
# Contrôles :
#   - processus correspondant à -p plus ancien que -w / -c minutes (défaut 360
#     / 1440)
#   - aucun processus correspondant → OK : le travail est terminé
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Sauvegarde qui doit tenir en six heures :
#   ./check_processus_duree.sh -p 'borg create|rsync .*sauvegarde' -w 360 -c 600
#
#   Scripts d'un compte de service :
#   ./check_processus_duree.sh -p 'traitement\.sh' -u batch -w 60 -c 120
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_processus_duree]=/usr/lib/nagios/plugins/check_processus_duree.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

motif=""
utilisateur=""
seuil_warning=360
seuil_critical=1440

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Expression régulière cherchée dans la ligne de commande (obligatoire)
  -u  Compte propriétaire (défaut : tous)
  -w  Durée avant WARNING, en minutes (défaut 360)
  -c  Durée avant CRITICAL, en minutes (défaut 1440)
AIDE
}

while getopts "p:u:w:c:h" opt; do
    case $opt in
        p) motif="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Durée des processus"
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

[[ -n "$motif" ]] || { echo "UNKNOWN - ${prefixe} : préciser le motif avec -p"; exit $UNKNOWN; }
printf '' | grep -qE -- "$motif"; (( $? == 2 )) && { echo "UNKNOWN - ${prefixe} : expression régulière invalide (${motif})"; exit $UNKNOWN; }
if [[ -n "$utilisateur" ]]; then id "$utilisateur" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : compte ${utilisateur} inconnu"; exit $UNKNOWN; }; fi
# La sonde et ses ancêtres (sh, sudo, nrpe) portent le motif dans leur propre ligne de commande
ancetres=" $$ "; pere=$PPID
while (( pere > 1 )); do ancetres+="${pere} "; pere=$(awk '/^PPid:/ { print $2 }' "/proc/${pere}/status" 2>/dev/null); pere=${pere:-0}; done
liste=$(LC_ALL=C ps -eo pid=,ppid=,etimes=,user:32=,args= 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : ps en échec"; exit $UNKNOWN; }
nombre=0; doyen=0
while read -r pid ppid age proprietaire commande; do
    [[ "$ancetres" == *" ${pid} "* || "$ppid" == "$$" ]] && continue
    [[ -n "$utilisateur" && "$proprietaire" != "$utilisateur" ]] && continue
    grep -qE -- "$motif" <<< "$commande" || continue
    nombre=$((nombre + 1)); (( age > doyen )) && doyen=$age
    comparer "$((age / 60))" "$seuil_warning" "$seuil_critical" "${commande:0:80} (${pid}, ${proprietaire}) tourne depuis $(duree "$age")"
done < <(grep -E -- "$motif" <<< "$liste")
mesure processus "$nombre"
mesure duree_maximale "$((doyen / 60))" "min" "$seuil_warning" "$seuil_critical"
(( nombre == 0 )) && conclure "aucun processus en cours pour « ${motif} »"
conclure "${nombre} processus en cours, le plus ancien depuis $(duree "$doyen")"
