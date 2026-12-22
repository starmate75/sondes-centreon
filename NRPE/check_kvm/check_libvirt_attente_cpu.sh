#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_attente_cpu.sh
# Description : Mesure, depuis l'hyperviseur, le temps que chaque machine
#               virtuelle passe à attendre un processeur : l'équivalent KVM du
#               CPU Ready de VMware
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_libvirt_attente_cpu.sh [-u <valeur>] [-w <n>] [-c <n>]
#               [-d <n>] [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le processeur de l'hôte n'est qu'à 70 %, et pourtant une machine rame : ses
# processeurs virtuels sont prêts, mais font la queue. C'est le prix de la
# surallocation, invisible dans le taux d'occupation. Dans l'invité, c'est
# check_cpu_vole.sh qui le montre ; ici, toutes les machines sont vues d'un
# coup, y compris celles qu'on n'administre pas.
#
# Droits : root, ou un compte du groupe libvirt
#
# Contrôles :
#   - part du temps passée en file d'attente (run_delay du noyau), moyenne des
#     processeurs virtuels d'une machine ≥ -w / -c % (défaut 5 / 20)
#   - compteur absent (libvirt antérieur à 7.10) → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Mesure plus longue :
#   ./check_libvirt_attente_cpu.sh -d 15 -w 3 -c 10
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_libvirt_attente_cpu]=/usr/lib/nagios/plugins/check_libvirt_attente_cpu.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

uri="qemu:///system"
seuil_warning=5
seuil_critical=20
duree_mesure=5
exclusion=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Connexion libvirt (défaut qemu:///system)
  -w  Attente par processeur virtuel avant WARNING, en % du temps (défaut 5)
  -c  Attente par processeur virtuel avant CRITICAL, en % du temps (défaut 20)
  -d  Durée de la mesure, en secondes (défaut 5)
  -E  Expression régulière des domaines à ignorer
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "u:w:c:d:E:t:h" opt; do
    case $opt in
        u) uri="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        d) duree_mesure="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical duree_mesure delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v virsh >/dev/null 2>&1 || { echo "UNKNOWN - virsh introuvable"; exit $UNKNOWN; }

prefixe="Attente processeur"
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

codes_admis="0|1"
relever() { awk '/^Domain:/ { d = $2; gsub(/\x27/, "", d) } /vcpu\.[0-9]+\.delay=/ { split($1, c, "="); s[d] += c[2]; n[d]++ } END { for (d in s) printf "%s %.0f %d\n", d, s[d], n[d] }' <<< "$1"; }
executer avant virsh -c "$uri" domstats --vcpu --list-running
(( code_retour == 0 )) || { echo "UNKNOWN - ${prefixe} : virsh a échoué ($(tail -n 1 "$journal_erreurs" | tr '|' '/' | cut -c1-140))"; exit $UNKNOWN; }
t0=$(date +%s%N); marche=$(grep -c '^Domain:' <<< "$avant")
if (( marche == 0 )); then mesure machines 0; conclure "aucune machine en marche"; fi
[[ "$avant" == *".delay="* ]] || { echo "UNKNOWN - ${prefixe} : libvirt ne donne pas le temps d'attente (version 7.10 ou plus récente nécessaire)"; exit $UNKNOWN; }
sleep "$duree_mesure"
executer apres virsh -c "$uri" domstats --vcpu --list-running
t1=$(date +%s%N); anciens=$(relever "$avant"); total=0; pire=0; pire_nom=""
while read -r nom valeur n; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    ancien=$(awk -v d="$nom" '$1 == d { print $2 }' <<< "$anciens"); [[ -n "$ancien" ]] || continue
    total=$((total + 1))
    part=$(LC_ALL=C awk -v a="$ancien" -v b="$valeur" -v t="$((t1 - t0))" -v n="$n" 'BEGIN { v = (b - a) * 100 / t / n; printf "%.1f", v < 0 ? 0 : v }')
    LC_ALL=C awk -v a="$part" -v b="$pire" 'BEGIN { exit !(a >= b) }' && { pire=$part; pire_nom=$nom; }
    comparer "$part" "$seuil_warning" "$seuil_critical" "${nom} : ${part} % du temps à attendre un processeur"
done < <(relever "$apres")
mesure machines "$total"
mesure attente_maximale "$pire" "%" "$seuil_warning" "$seuil_critical"
conclure "${total} machine(s), attente de ${pire} % au plus${pire_nom:+ (${pire_nom})}"
