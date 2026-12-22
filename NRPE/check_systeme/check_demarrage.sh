#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_demarrage.sh
# Description : Mesure la durée du dernier démarrage de la machine et nomme les
#               services qui l'ont ralenti
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_demarrage.sh [-w <n>] [-c <n>] [-F] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un montage réseau absent ou une unité qui attend son délai de 90 s allonge
# chaque redémarrage sans rien casser. On le découvre le jour où il faut
# repartir vite. La valeur ne change qu'au redémarrage : un contrôle par heure
# suffit.
#
# Contrôles :
#   - durée jusqu'à la fin du démarrage ≥ -w / -c (défaut 120 / 300 s), avec
#     les trois unités les plus lentes
#   - démarrage jamais terminé (une tâche encore en attente) → WARNING passé 10
#     minutes
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur physique, au micrologiciel lent :
#   ./check_demarrage.sh -F -w 90 -c 180
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_demarrage]=/usr/lib/nagios/plugins/check_demarrage.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=120
seuil_critical=300
sans_micrologiciel=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Durée avant WARNING, en secondes (défaut 120)
  -c  Durée avant CRITICAL, en secondes (défaut 300)
  -F  Ne pas compter le micrologiciel et le chargeur
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "w:c:Ft:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        F) sans_micrologiciel=1 ;;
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
for outil in systemd-analyze timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Démarrage"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

# Lance une commande et range sa sortie dans la variable nommée $1. Un échec
# termine la sonde en UNKNOWN, sauf code retour prévu dans codes_admis
executer() {
    local contenu_lu
    contenu_lu=$(timeout "$delai" "${@:2}" 2>"$journal_erreurs" </dev/null)
    code_retour=$?
    (( code_retour == 124 )) && { echo "UNKNOWN - ${prefixe} : $2 sans réponse en ${delai} s"; exit $UNKNOWN; }
    if [[ ! "$code_retour" =~ ^(${codes_admis:-0})$ ]]; then
        contenu_lu=$(grep -v '^ *$' "$journal_erreurs" | tail -1)
        [[ -z "$contenu_lu" ]] && contenu_lu="code retour ${code_retour}"
        echo "UNKNOWN - ${prefixe} : $2 a échoué ($(tr '|' '/' <<< "$contenu_lu" | cut -c1-160))"
        exit $UNKNOWN
    fi
    printf -v "$1" '%s' "$contenu_lu"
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

# Code 1 : démarrage pas encore terminé
codes_admis="0|1"
executer ligne systemd-analyze time
# Une durée systemd (1min 30.5s) en secondes
secondes() {
    LC_ALL=C awk -v t="$1" 'BEGIN { n = split(t, m, " "); for (i = 1; i <= n; i++) { v = m[i] + 0; if (m[i] ~ /ms$/) s += v / 1000; else if (m[i] ~ /us$/) s += v / 1000000; else if (m[i] ~ /min$/) s += v * 60; else if (m[i] ~ /h$/) s += v * 3600; else s += v } printf "%.1f", s }'
}
# Les trois unités les plus lentes ; une unité lente n'a pas forcément retardé les autres
lentes=$(timeout "$delai" systemd-analyze blame --no-pager 2>/dev/null | grep -vE '\.device$' | head -3 | awk '{ u = $NF; $NF = ""; sub(/ +$/, ""); printf "%s%s (%s)", (NR > 1 ? ", " : ""), u, $0 }')
if (( code_retour == 1 )) || [[ "$ligne" != *" = "* ]]; then
    allume=$(cut -d. -f1 /proc/uptime)
    attente=$(timeout "$delai" systemctl list-jobs --no-legend --no-pager 2>/dev/null | awk '{ printf "%s%s", (NR > 1 ? ", " : ""), $2 }' | cut -c1-150)
    (( allume > 600 )) && signaler $WARNING "démarrage jamais terminé après $(duree "$allume"), en attente : ${attente:-inconnu}"
    conclure "démarrage en cours depuis $(duree "$allume")"
fi
ligne=${ligne%%$'\n'*}
total=$(secondes "${ligne##* = }")
micro=0
for etape in firmware loader; do
    valeur=$(grep -oE "[0-9a-z. ]+ \(${etape}\)" <<< "$ligne" | sed "s/ (${etape})//")
    [[ -n "$valeur" ]] && micro=$(LC_ALL=C awk -v a="$micro" -v b="$(secondes "$valeur")" 'BEGIN { printf "%.1f", a + b }')
done
(( sans_micrologiciel == 1 )) && total=$(LC_ALL=C awk -v a="$total" -v b="$micro" 'BEGIN { printf "%.1f", a - b }')
comparer "$total" "$seuil_warning" "$seuil_critical" "démarrage en ${total} s, le plus long : ${lentes}"
mesure duree "$total" "s" "$seuil_warning" "$seuil_critical"
mesure micrologiciel "$micro" "s"
conclure "démarrage en ${total} s, le plus long : ${lentes}"
