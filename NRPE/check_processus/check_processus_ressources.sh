#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_processus_ressources.sh
# Description : Mesure ce que consomme un programme précis, tous ses processus
#               réunis : processeur, mémoire, descripteurs ouverts et fils
#               d'exécution
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_processus_ressources.sh [-p <valeur>] [-u <valeur>]
#               [-m <n>] [-M <n>] [-x <n>] [-X <n>] [-f <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Pour suivre une fuite de mémoire sur des semaines, ou prouver qu'une nouvelle
# version consomme plus que l'ancienne : la courbe compte autant que le seuil.
# La mémoire est la part réelle de chaque processus (PSS), sans compter dix
# fois les bibliothèques communes ; à défaut de droits, c'est la mémoire
# résidente.
#
# Contrôles :
#   - mémoire totale ≥ -m / -M Mo, processeur ≥ -x / -X % d'un cœur
#     (facultatifs), mesuré sur deux secondes
#   - descripteurs ouverts d'un processus ≥ -f % de sa limite (défaut 80) →
#     WARNING
#   - aucun processus → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Une application Java :
#   ./check_processus_ressources.sh -p 'java .*boutique\.jar' -m 4096 -M 6144 -x 300
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_processus_ressources]=/usr/lib/nagios/plugins/check_processus_ressources.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

motif=""
utilisateur=""
memoire_warning=""
memoire_critical=""
cpu_warning=""
cpu_critical=""
descripteurs=80

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Expression régulière cherchée dans la ligne de commande (obligatoire)
  -u  Compte propriétaire (défaut : tous)
  -m  Mémoire avant WARNING, en Mo (facultatif)
  -M  Mémoire avant CRITICAL, en Mo (facultatif)
  -x  Processeur avant WARNING, en % d'un cœur (facultatif)
  -X  Processeur avant CRITICAL, en % d'un cœur (facultatif)
  -f  Descripteurs d'un processus avant WARNING, en % de sa limite (défaut 80)
AIDE
}

while getopts "p:u:m:M:x:X:f:h" opt; do
    case $opt in
        p) motif="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        m) memoire_warning="$OPTARG" ;;
        M) memoire_critical="$OPTARG" ;;
        x) cpu_warning="$OPTARG" ;;
        X) cpu_critical="$OPTARG" ;;
        f) descripteurs="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in memoire_warning memoire_critical cpu_warning cpu_critical descripteurs; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Ressources"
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
ancetres=" $$ "; pere=$PPID
while (( pere > 1 )); do ancetres+="${pere} "; pere=$(awk '/^PPid:/ { print $2 }' "/proc/${pere}/status" 2>/dev/null); pere=${pere:-0}; done
pids=(); liste=$(LC_ALL=C ps -eo pid=,ppid=,user:32=,args= 2>/dev/null)
while read -r pid ppid proprietaire _; do
    [[ "$ancetres" == *" ${pid} "* || "$ppid" == "$$" ]] && continue
    [[ -n "$utilisateur" && "$proprietaire" != "$utilisateur" ]] && continue
    pids+=("$pid")
done < <(MOTIF="$motif" awk '{ l = $0; sub(/^ *[0-9]+ +[0-9]+ +[^ ]+ +/, "", l); if (l ~ ENVIRON["MOTIF"]) print }' <<< "$liste")
(( ${#pids[@]} == 0 )) && { signaler $CRITICAL "aucun processus pour « ${motif} »"; mesure processus 0; conclure ""; }
# Temps processeur consommé par ces processus, en tops d'horloge
temps_cpu() { local p; for p in "${pids[@]}"; do cat "/proc/${p}/stat" 2>/dev/null; done | awk '{ sub(/^.*\) /, ""); s += $12 + $13 } END { printf "%d", s }'; }
debut=$(temps_cpu); t0=$(date +%s%N); sleep 2; fin_cpu=$(temps_cpu); t1=$(date +%s%N)
cpu=$(LC_ALL=C awk -v a="$debut" -v b="$fin_cpu" -v h="$(getconf CLK_TCK)" -v d="$((t1 - t0))" 'BEGIN { v = (b - a) / h / (d / 1e9) * 100; printf "%.1f", (v < 0 ? 0 : v) }')
memoire=0; fils=0; ouverts=0; genre="PSS"
for pid in "${pids[@]}"; do
    pss=$(awk '/^Pss:/ { print $2; exit }' "/proc/${pid}/smaps_rollup" 2>/dev/null)
    [[ -z "$pss" ]] && { genre="résidente"; pss=$(awk '/^VmRSS:/ { print $2 }' "/proc/${pid}/status" 2>/dev/null); }
    memoire=$((memoire + ${pss:-0}))
    fils=$((fils + $(awk '/^Threads:/ { print $2 }' "/proc/${pid}/status" 2>/dev/null || echo 0)))
    [[ -r "/proc/${pid}/fd" ]] || continue
    nb=$(find "/proc/${pid}/fd" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l); ouverts=$((ouverts + nb))
    limite=$(awk '/^Max open files/ { print $4 }' "/proc/${pid}/limits" 2>/dev/null)
    [[ "$limite" =~ ^[0-9]+$ ]] && (( limite > 0 )) && comparer "$((nb * 100 / limite))" "$descripteurs" "" "processus ${pid} : ${nb} descripteurs ouverts sur ${limite}"
done
comparer "$((memoire / 1024))" "$memoire_warning" "$memoire_critical" "mémoire de $((memoire / 1024)) Mo"
comparer "$cpu" "$cpu_warning" "$cpu_critical" "processeur à ${cpu} % d'un cœur"
mesure processus "${#pids[@]}"
mesure memoire "$((memoire / 1024))" "Mo" "$memoire_warning" "$memoire_critical"
mesure processeur "$cpu" "%" "$cpu_warning" "$cpu_critical"
mesure fils "$fils"
mesure descripteurs "$ouverts"
conclure "${#pids[@]} processus, $((memoire / 1024)) Mo (${genre}), ${cpu} % d'un cœur, ${fils} fil(s), ${ouverts} descripteur(s)"
