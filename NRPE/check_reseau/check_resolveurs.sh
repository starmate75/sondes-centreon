#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_resolveurs.sh
# Description : Interroge un par un tous les résolveurs DNS configurés sur un
#               serveur et compare leurs réponses
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_resolveurs.sh [-n <valeur>] [-r <valeur>] [-w <n>]
#               [-m <n>] [-D] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un serveur a deux résolveurs, et le premier est mort : chaque connexion
# attend cinq secondes avant de passer au second. Les applications sont «
# lentes », le DNS « marche ». Un test ordinaire ne le voit pas, puisqu'il
# finit par obtenir une réponse.
#
# Contrôles :
#   - résolveur muet, ou répondant SERVFAIL ou REFUSED → WARNING ; tous →
#     CRITICAL
#   - temps de réponse ≥ -w ms (défaut 500) → WARNING
#   - moins de -m résolveurs configurés (défaut 2) → WARNING
#   - avec -D, réponses différentes pour un même nom → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Nom interne, identique partout :
#   ./check_resolveurs.sh -n intranet.exemple.lan -D
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_resolveurs]=/usr/lib/nagios/plugins/check_resolveurs.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

noms="example.com"
resolveurs=""
seuil_warning=500
minimum=2
differences=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -n  Noms à résoudre, séparés par des virgules (défaut example.com)
  -r  Résolveurs à tester, séparés par des virgules (défaut : ceux du système)
  -w  Temps de réponse avant WARNING, en ms (défaut 500)
  -m  Nombre minimal de résolveurs configurés avant WARNING (défaut 2)
  -D  Signaler les réponses différentes d'un résolveur à l'autre
AIDE
}

while getopts "n:r:w:m:Dh" opt; do
    case $opt in
        n) noms="$OPTARG" ;;
        r) resolveurs="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        m) minimum="$OPTARG" ;;
        D) differences=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning minimum; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v dig >/dev/null 2>&1 || { echo "UNKNOWN - dig introuvable"; exit $UNKNOWN; }

prefixe="Résolveurs"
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

liste=${resolveurs//,/ }
if [[ -z "$liste" ]]; then
    liste=$(awk '$1 == "nameserver" { print $2 }' /etc/resolv.conf)
    # systemd-resolved cache les vrais résolveurs derrière une adresse locale
    if [[ "$liste" == "127.0.0.53" ]] && command -v resolvectl >/dev/null; then liste=$(resolvectl dns 2>/dev/null | sed 's/^[^:]*://' | tr ' ' '\n' | sed 's/#.*//' | grep . | sort -u); fi
fi
[[ -n "$liste" ]] || { echo "UNKNOWN - ${prefixe} : aucun résolveur configuré"; exit $UNKNOWN; }
travail=$(mktemp -d) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -rf "$travail"' EXIT
total=0; sains=0; pire=0; pire_nom=""; declare -A reponses=()
for r in $liste; do for n in ${noms//,/ }; do dig +time=3 +tries=1 "@${r}" "$n" > "${travail}/$(tr -c 'a-zA-Z0-9.\n' '_' <<< "${r}~${n}")" 2>&1 & done; done
wait
for r in $liste; do
    total=$((total + 1)); echec=""; lent=0
    for n in ${noms//,/ }; do
        f="${travail}/$(tr -c 'a-zA-Z0-9.\n' '_' <<< "${r}~${n}")"; code=$(sed -nE 's/.*status: ([A-Z]+),.*/\1/p' "$f" | head -n 1); ms=$(sed -nE 's/^;; Query time: ([0-9]+) msec.*/\1/p' "$f")
        if [[ -z "$code" ]]; then echec="muet"; break; fi
        [[ "$code" == "NOERROR" || "$code" == "NXDOMAIN" ]] || { echec="${code} pour ${n}"; break; }
        (( ${ms:-0} > lent )) && lent=$ms
        lu=$(awk '/^;; ANSWER SECTION/ { p = 1; next } /^$/ { p = 0 } p { print $4, $5 }' "$f" | sort | paste -sd';'); [[ -z "$lu" ]] && lu="$code"
        reponses[$n]+="${lu}"$'\n'
    done
    if [[ -n "$echec" ]]; then signaler $WARNING "${r} ${echec}"; continue; fi
    sains=$((sains + 1)); (( lent > pire )) && { pire=$lent; pire_nom=$r; }
    comparer "$lent" "$seuil_warning" "" "${r} répond en ${lent} ms"
done
(( sains == 0 )) && signaler $CRITICAL "aucun résolveur utilisable"
(( total < ${minimum%.*} )) && signaler $WARNING "un seul résolveur configuré ($(head -n 1 <<< "$liste")), aucun secours"
if (( differences == 1 )); then for n in "${!reponses[@]}"; do (( $(grep . <<< "${reponses[$n]}" | sort -u | grep -c .) > 1 )) && signaler $WARNING "réponses différentes pour ${n}"; done; fi
mesure resolveurs "$total"
mesure resolveurs_utilisables "$sains"
mesure reponse_maximale "$pire" "ms" "$seuil_warning"
conclure "${sains} résolveur(s) utilisable(s) sur ${total}, le plus lent en ${pire} ms (${pire_nom})"
