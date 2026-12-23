#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_traps_inconnus.sh
# Description : Compte les traps SNMP reçus sans définition, par OID et par
#               émetteur, dans le journal de centreontrapd ou de SNMPTT
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_traps_inconnus.sh [-l <valeur>] [-m <n>] [-w <n>]
#               [-c <n>] [-E <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un équipement neuf ou mis à jour envoie des traps que Centreon ne connaît pas
# : ils sont jetés, et l'alerte avec eux. Le journal des inconnus est la liste
# exacte des MIB qui manquent.
#
# Dans Centreon, ce journal n'est pas actif d'origine. Il s'active dans
# /etc/centreon/centreontrapd.pm : unknown_trap_enable => 1 et
# unknown_trap_mode => 1, puis redémarrage de centreontrapd.
#
# Contrôles :
#   - Traps reçus sans définition dans la durée observée, OID les plus
#     fréquents nommés
#   - Journal introuvable ou illisible → UNKNOWN : aucun contrôle n'est fait
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   SNMPTT, sur la dernière journée :
#   ./check_traps_inconnus.sh -l /var/log/snmptt/snmpttunknown.log -m 1440
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_traps_inconnus]=/usr/lib/nagios/plugins/check_traps_inconnus.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

journal=""
minutes=60
inconnus_warn=1
inconnus_crit=""
exclusion=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -l  Journal des traps inconnus (défaut : celui de centreontrapd, sinon celui
      de SNMPTT)
  -m  Durée observée en minutes (défaut 60)
  -w  Traps inconnus dans cette durée, WARNING (défaut 1)
  -c  Traps inconnus dans cette durée, CRITICAL (défaut : aucun)
  -E  Expression régulière des traps à ignorer, « émetteur OID »
AIDE
}

while getopts "l:m:w:c:E:h" opt; do
    case $opt in
        l) journal="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
        w) inconnus_warn="$OPTARG" ;;
        c) inconnus_crit="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in minutes inconnus_warn inconnus_crit; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Traps inconnus"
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

if [[ -z "$journal" ]]; then
    journal=/var/log/centreon/centreontrapd_unknown.log
    [[ ! -e "$journal" && -e /var/log/snmptt/snmpttunknown.log ]] && journal=/var/log/snmptt/snmpttunknown.log
fi
[[ -e "$journal" ]] || { echo "UNKNOWN - ${prefixe} : ${journal} absent, journal des traps inconnus à activer"; exit $UNKNOWN; }
[[ -r "$journal" ]] || { echo "UNKNOWN - ${prefixe} : ${journal} illisible par $(id -un)"; exit $UNKNOWN; }
debut=$(LC_ALL=C date -d "-${minutes%.*} minutes" '+%Y-%m-%d %H:%M:%S')
# centreontrapd : « 2026-01-31 10:00:00 - Trap received from <hôte>: <OID> » ;
# SNMPTT : « Sat Jan 31 10:00:00 2026: Unknown trap (<OID>) received from <hôte> at: »
lignes=$(LC_ALL=C awk -v debut="$debut" -v s="$SEP" '
    BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", m, " "); for (i in m) mois[m[i]] = i }
    / - Trap received from / {
        if (substr($0, 1, 19) < debut) next
        ligne = $0; sub(/^.* - Trap received from /, "", ligne)
        i = match(ligne, /: [^ ]*$/); print substr(ligne, 1, i - 1) s substr(ligne, i + 2); next }
    /: Unknown trap \(/ {
        annee = $5; sub(/:$/, "", annee)
        if (sprintf("%04d-%02d-%02d %s", annee, mois[$2], $3, $4) < debut) next
        match($0, /\([^)]*\)/); oid = substr($0, RSTART + 1, RLENGTH - 2)
        ligne = $0; sub(/^.*received from /, "", ligne); sub(/ at:.*$/, "", ligne); print ligne s oid }' "$journal")
total=0
declare -A par_oid=() emetteurs=()
while IFS="$SEP" read -r emetteur oid; do
    [[ -z "$emetteur" ]] && continue
    [[ -n "$exclusion" && "${emetteur} ${oid}" =~ $exclusion ]] && continue
    total=$((total + 1))
    par_oid[$oid]=$(( ${par_oid[$oid]:-0} + 1 ))
    emetteurs[$emetteur]=1
done <<< "$lignes"
details=$(for oid in "${!par_oid[@]}"; do echo "${par_oid[$oid]} ${oid}"; done | sort -rn | head -3 | awk '{ printf "%s%s (%s)", (NR > 1 ? ", " : ""), $2, $1 }')
comparer "$total" "$inconnus_warn" "$inconnus_crit" "${total} trap(s) sans définition en $(duree $((${minutes%.*} * 60))) de ${#emetteurs[@]} émetteur(s) : ${details}"
mesure traps_inconnus "$total" "" "$inconnus_warn" "$inconnus_crit"
mesure oid_inconnus "${#par_oid[@]}"
mesure emetteurs "${#emetteurs[@]}"
conclure "aucun trap sans définition en $(duree $((${minutes%.*} * 60)))"
