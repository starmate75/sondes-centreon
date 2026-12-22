#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_filtres.sh
# Description : Vérifie que les machines libvirt sont protégées par un filtre
#               réseau contre l'usurpation d'adresse, et que ces filtres
#               existent
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_libvirt_filtres.sh [-u <valeur>] [-f <valeur>] [-w <n>]
#               [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Sans filtre, une machine louée à un tiers ou compromise peut prendre
# l'adresse de la passerelle et recevoir le trafic de toutes les autres. Le
# filtre clean-traffic, livré avec libvirt, l'interdit, à condition d'avoir été
# attaché à l'interface.
#
# Droits : root, ou un compte du groupe libvirt
#
# Contrôles :
#   - interfaces de machines en marche sans filtre, ou avec un autre que -f ≥
#     -w (défaut 1) → WARNING
#   - filtre cité mais non défini sur l'hôte → CRITICAL : la machine ne
#     redémarrera pas
#   - filtre cité, machine en marche, mais aucune liaison active → CRITICAL :
#     filtre non appliqué
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Même filtre exigé partout :
#   ./check_libvirt_filtres.sh -f '^clean-traffic'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_libvirt_filtres]=/usr/lib/nagios/plugins/check_libvirt_filtres.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

uri="qemu:///system"
filtre=""
seuil_warning=1
exclusion=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Connexion libvirt (défaut qemu:///system)
  -f  Filtre exigé sur chaque interface, expression régulière (défaut :
      n'importe lequel)
  -w  Interfaces sans filtre avant WARNING (défaut 1)
  -E  Expression régulière des domaines à ignorer
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "u:f:w:E:t:h" opt; do
    case $opt in
        u) uri="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v virsh >/dev/null 2>&1 || { echo "UNKNOWN - virsh introuvable"; exit $UNKNOWN; }

prefixe="Filtres réseau libvirt"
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

executer domaines virsh -c "$uri" list --name
executer filtres virsh -c "$uri" nwfilter-list
codes_admis="0|1"; executer liaisons virsh -c "$uri" nwfilter-binding-list
liaisons_connues=$(( code_retour == 0 ))
total=0; nues=0; liste=""
while IFS= read -r domaine; do
    [[ -z "$domaine" ]] && continue
    [[ -n "$exclusion" && "$domaine" =~ $exclusion ]] && continue
    executer xml virsh -c "$uri" dumpxml "$domaine"
    [[ -n "$xml" ]] || { signaler $UNKNOWN "${domaine} : définition illisible"; continue; }
    while IFS="$SEP" read -r carte pose; do
        [[ -z "$carte" ]] && continue
        total=$((total + 1))
        if [[ -z "$pose" ]]; then nues=$((nues + 1)); liste+="${liste:+, }${domaine} ${carte}"; continue; fi
        if ! awk 'NR > 2 { print $2 }' <<< "$filtres" | grep -qxF "$pose"; then signaler $CRITICAL "${domaine} ${carte} : filtre ${pose} introuvable"; continue; fi
        if (( liaisons_connues == 1 )) && ! awk -v c="$carte" '$1 == c { t = 1 } END { exit !t }' <<< "$liaisons"; then signaler $CRITICAL "${domaine} ${carte} : filtre ${pose} non appliqué"; fi
        [[ -n "$filtre" && ! "$pose" =~ $filtre ]] && { nues=$((nues + 1)); liste+="${liste:+, }${domaine} ${carte} (${pose})"; }
    done <<< "$(awk -v s="$SEP" -v q="'" '/<interface / { d = 1; c = "sans nom"; f = "" } d && /<target dev=/ { split($0, a, q); c = a[2] } d && /<filterref filter=/ { split($0, a, q); f = a[2] } /<\/interface>/ { print c s f; d = 0 }' <<< "$xml")"
done <<< "$domaines"
(( nues > 0 )) && comparer "$nues" "$seuil_warning" "" "${nues} interface(s) sans filtre${filtre:+ conforme} : ${liste:0:300}"
mesure interfaces "$total"
mesure interfaces_sans_filtre "$nues" "" "$seuil_warning"
conclure "${total} interface(s), toutes filtrées"
