#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bind.sh
# Description : Contrôle un serveur DNS BIND : zones non chargées, zones
#               secondaires proches de l'expiration et saturation des clients
#               récursifs
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_bind.sh [-w <n>] [-c <n>] [-r <n>] [-E <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un secondaire coupé de son primaire répond normalement pendant des jours.
# Puis la zone expire et il répond SERVFAIL, un dimanche en général. Et une
# faute de frappe dans un fichier de zone ne fait pas échouer le rechargement :
# seule cette zone disparaît.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - named muet → CRITICAL
#   - zone déclarée mais non chargée → CRITICAL
#   - zone secondaire : part de la durée d'expiration écoulée ≥ -w / -c %
#     (défaut 50 / 80)
#   - clients récursifs ≥ -r % de la limite (défaut 80) → WARNING
#   - configuration refusée par named-checkconf → CRITICAL : named ne
#     redémarrera pas
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Secondaire public, zones inverses comprises :
#   ./check_bind.sh -E '^(localhost|\.)$'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_bind]=/usr/bin/sudo /usr/lib/nagios/plugins/check_bind.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=50
seuil_critical=80
recursifs=80
exclusion="^(localhost|[0-9.]+in-addr\.arpa|[0-9a-f.]+ip6\.arpa|\.)$"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Part de la durée d'expiration écoulée sans rafraîchissement avant
      WARNING, en % (défaut 50)
  -c  Même mesure avant CRITICAL, en % (défaut 80)
  -r  Clients récursifs simultanés avant WARNING, en % de la limite (défaut 80)
  -E  Zones à ignorer, expression régulière (défaut : zones locales)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "w:c:r:E:t:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        r) recursifs="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical recursifs delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in rndc named-checkconf; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="BIND"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
}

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

exiger_root
codes_admis="[0-9]+"
executer situation rndc status
if (( code_retour != 0 )); then
    raison=$(grep -v '^ *$' "$journal_erreurs" | tail -n 1)
    [[ "$raison" == *"permission denied"* || "$raison" == *"bad auth"* ]] && { echo "UNKNOWN - ${prefixe} : rndc refusé (${raison:0:120})"; exit $UNKNOWN; }
    echo "CRITICAL - ${prefixe} : named ne répond pas (${raison:0:120})"; exit $CRITICAL
fi
version=$(sed -nE 's/^version: BIND ([^ ]+).*/\1/p' <<< "$situation" | head -n 1)
executer _controle named-checkconf
(( code_retour == 0 )) || signaler $CRITICAL "configuration refusée : $(cat "$journal_erreurs" - <<< "$_controle" | grep -m1 . | cut -c1-160)"
IFS=/ read -r actuels _ limite < <(sed -nE 's/^recursive clients: *//p' <<< "$situation")
part=$(( ${limite:-0} > 0 ? actuels * 100 / limite : 0 )); comparer "$part" "$recursifs" "" "${actuels} clients récursifs sur ${limite} (${part} %)"
executer zones named-checkconf -l
total=0; secondaires=0; pire=0; pire_nom=""; maintenant=$(date +%s)
while read -r zone classe vue type; do
    # En cas d'erreur, named-checkconf écrit ses messages au milieu de la liste
    [[ ! "$classe" =~ ^(IN|CH|HS)$ || "$type" == "hint" || "$type" == "forward" || "$type" == "redirect" ]] && continue
    [[ -n "$exclusion" && "$zone" =~ $exclusion ]] && continue
    total=$((total + 1)); precision=(); [[ "$vue" != "_default" ]] && precision=("$classe" "$vue")
    executer detail rndc zonestatus "$zone" "${precision[@]}"
    if (( code_retour != 0 )); then signaler $CRITICAL "zone ${zone} non chargée"; continue; fi
    expire=$(sed -nE 's/^expires: //p' <<< "$detail"); [[ -z "$expire" ]] && continue
    secondaires=$((secondaires + 1)); expire=$(date -d "$expire" +%s 2>/dev/null) || continue
    # La durée d'expiration n'est écrite que dans l'enregistrement SOA
    duree_zone=$(dig +short +norecurse +time=2 +tries=1 @127.0.0.1 "$zone" SOA 2>/dev/null | awk '{ print $6 }'); [[ "$duree_zone" =~ ^[1-9][0-9]*$ ]] || duree_zone=604800
    ecoulee=$(( 100 - (expire - maintenant) * 100 / duree_zone )); (( ecoulee < 0 )) && ecoulee=0
    (( ecoulee > pire )) && { pire=$ecoulee; pire_nom=$zone; }
    comparer "$ecoulee" "$seuil_warning" "$seuil_critical" "zone ${zone} plus rafraîchie, expire dans $(duree $((expire - maintenant)))"
done <<< "$zones"
mesure zones "$total"
mesure zones_secondaires "$secondaires"
mesure clients_recursifs "${actuels:-0}" "" "$(( ${limite:-0} * ${recursifs%.*} / 100 ))"
mesure expiration_ecoulee "$pire" "%" "$seuil_warning" "$seuil_critical"
conclure "version ${version}, ${total} zone(s) chargée(s) dont ${secondaires} secondaire(s)${pire_nom:+, la moins fraîche à ${pire} % (${pire_nom})}"
