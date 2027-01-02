#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rear.sh
# Description : Vérifie que l'image de secours ReaR existe, qu'elle est récente
#               et qu'elle correspond encore aux disques de la machine
# Version     : 1.1
# Modif       : 1.1 : dernier journal cherché avec find
# Usage       : ./check_rear.sh [-i <valeur>] [-w <n>] [-c <n>] [-L] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'image de secours sert à reconstruire la machine sur un matériel vide. Un
# disque ajouté, un volume agrandi, et elle recréera l'ancienne disposition. «
# rear checklayout » compare les deux ; il est prévu pour être lancé chaque
# nuit, ce que personne ne fait.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - aucune image jamais créée → CRITICAL
#   - image plus vieille que -w / -c jours (défaut 35 / 95)
#   - dernière création en échec → CRITICAL
#   - disposition des disques changée depuis l'image → WARNING, sauf avec -L
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Image ISO sur un partage monté :
#   ./check_rear.sh -i '/mnt/secours/srv-exemple/*.iso'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_rear]=/usr/bin/sudo /usr/lib/nagios/plugins/check_rear.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

image=""
seuil_warning=35
seuil_critical=95
sans_disques=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -i  Image de secours ou motif, si elle est accessible localement (facultatif)
  -w  Âge de l'image avant WARNING, en jours (défaut 35)
  -c  Âge de l'image avant CRITICAL, en jours (défaut 95)
  -L  Ne pas comparer la disposition des disques (rear checklayout)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "i:w:c:Lt:h" opt; do
    case $opt in
        i) image="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        L) sans_disques=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in rear timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="ReaR"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
}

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

exiger_root
journal=$(find /var/log/rear -maxdepth 1 -name 'rear-*.log' ! -name '*.lockless*' ! -name '*checklayout*' -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n 1 | cut -d' ' -f2-)
if [[ -n "$image" ]]; then
    fichier=$(compgen -G "$image" | xargs -r -d '\n' ls -t 2>/dev/null | head -n 1); [[ -n "$fichier" ]] || { signaler $CRITICAL "aucune image (${image})"; conclure ""; }
    instant=$(stat -c %Y "$fichier")
else
    # Écrit à la fin d'une création réussie
    fichier=/var/lib/rear/layout/disklayout.conf; [[ -s "$fichier" ]] || { signaler $CRITICAL "aucune image jamais créée (rear mkrescue)"; conclure ""; }
    instant=$(stat -c %Y "$fichier")
fi
age=$(( ($(date +%s) - instant) / 86400 ))
comparer "$age" "$seuil_warning" "$seuil_critical" "image de secours vieille de ${age} j"
if [[ -n "$journal" ]]; then
    erreur=$(grep -E ' ERROR: |^ERROR: ' "$journal" | head -n 1 | sed -E 's/^[-0-9]+ [0-9:.]+ //;s/^ERROR: //' | cut -c1-140)
    [[ -n "$erreur" ]] && signaler $CRITICAL "dernière création en échec : ${erreur}"
fi
if (( sans_disques == 0 )); then
    timeout "$delai" rear checklayout >/dev/null 2>&1 </dev/null; code=$?
    case $code in 0) ;; 1) signaler $WARNING "disposition des disques ou configuration changée depuis l'image (rear mkrescue)" ;; 124) signaler $UNKNOWN "comparaison des disques interrompue après ${delai} s" ;; *) signaler $UNKNOWN "comparaison des disques impossible (code ${code})" ;; esac
fi
mesure age_image "$age" "j" "$seuil_warning" "$seuil_critical"
mesure anomalies "${#problemes[@]}" "" 1
conclure "image de ${age} j, conforme aux disques actuels"
