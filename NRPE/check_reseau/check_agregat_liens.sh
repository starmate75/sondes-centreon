#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_agregat_liens.sh
# Description : Surveille les agrégats de cartes réseau (bonding, LACP) : carte
#               perdue, négociation LACP partielle et débits différents
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_agregat_liens.sh [-i <valeur>] [-n <n>] [-b <n>]
#               [-f <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un agrégat sert à ne rien voir quand un câble lâche. Il y parvient si bien
# que la seconde carte peut rester morte des mois. En LACP, une carte dont le
# commutateur ne négocie plus reste « up » : elle rejoint un autre groupe, et
# ne transporte rien.
#
# Contrôles :
#   - agrégat absent, arrêté, ou sans aucune carte active → CRITICAL
#   - cartes actives sous -n, ou carte coupée → WARNING
#   - LACP : carte hors du groupe actif, ou partenaire inconnu
#     (00:00:00:00:00:00) → WARNING
#   - débits différents entre les cartes → WARNING
#   - coupures d'une carte sur -f minutes ≥ -b (défaut 3) → WARNING : câble ou
#     module instable
#   - aucun agrégat → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Agrégat de quatre cartes, deux suffisent :
#   ./check_agregat_liens.sh -i bond0 -n 2
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_agregat_liens]=/usr/lib/nagios/plugins/check_agregat_liens.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

agregats=""
minimum=""
bascules=3
fenetre=60

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -i  Agrégats exigés, séparés par des virgules (défaut : tous ceux présents)
  -n  Cartes actives exigées par agrégat (défaut : toutes)
  -b  Coupures d'une carte sur la période avant WARNING (défaut 3)
  -f  Période examinée pour les coupures, en minutes (défaut 60)
AIDE
}

while getopts "i:n:b:f:h" opt; do
    case $opt in
        i) agregats="$OPTARG" ;;
        n) minimum="$OPTARG" ;;
        b) bascules="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in minimum bascules fenetre; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Agrégat de liens"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_agregat_liens_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
premier_releve=""
[[ -s "$fichier_etat" ]] || premier_releve="premier relevé, hausses connues au prochain passage"

# Hausse d'un compteur sur les « fenetre » dernières minutes, rangée dans « hausse ».
# Comparer au seul passage précédent ferait retomber l'alerte dès le contrôle
# suivant, avant même qu'elle soit confirmée. Un compteur remis à zéro par un
# redémarrage repart de sa nouvelle valeur ; un compteur qui n'existait pas au
# passage précédent compte en entier
hausse_de() {
    hausse=$(awk -F"$SEP" -v cle="$1" -v valeur="$2" -v debut=$((maintenant - fenetre * 60)) '
        $2 == cle {
            if (vu && $1 >= debut) total += ($3 >= precedent) ? $3 - precedent : $3
            precedent = $3; vu = 1
        }
        END {
            if (vu) total += (valeur >= precedent) ? valeur - precedent : valeur
            else if (NR > 0) total = valeur
            printf "%.0f", total
        }' "$fichier_etat" 2>/dev/null)
    hausse=${hausse:-0}
    releves+=("${maintenant}${SEP}$1${SEP}$2")
}

# Conserve les relevés de la fenêtre, plus le dernier qui la précède
enregistrer() {
    local provisoire
    provisoire=$(mktemp "${fichier_etat}.XXXXXX" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : écriture impossible dans $(dirname "$fichier_etat")"; exit $UNKNOWN; }
    {
        awk -F"$SEP" -v debut=$((maintenant - fenetre * 60)) '
            $1 >= debut { if ($2 in ancien) { print ancien[$2]; delete ancien[$2] } print; next }
            $1 >= debut - 604800 { ancien[$2] = $0 }
            END { for (c in ancien) print ancien[c] }' "$fichier_etat" 2>/dev/null
        (( ${#releves[@]} > 0 )) && printf '%s\n' "${releves[@]}"
    } | sort -t "$SEP" -k1,1n > "$provisoire"
    mv -f "$provisoire" "$fichier_etat"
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
    local texte="$1${premier_releve:+ (${premier_releve})}" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

presents=""; [[ -d /proc/net/bonding ]] && presents=$(find /proc/net/bonding -type f -printf '%f\n' | sort)
[[ -n "${agregats}${presents}" ]] || { echo "UNKNOWN - ${prefixe} : aucun agrégat sur cette machine"; exit $UNKNOWN; }
total=0; cartes=0; actives=0
for nom in ${agregats:+${agregats//,/ }} $( [[ -z "$agregats" ]] && echo "$presents"); do
    total=$((total + 1)); f="/proc/net/bonding/${nom}"
    [[ -r "$f" ]] || { signaler $CRITICAL "${nom} absent"; continue; }
    etat_lien=$(cat "/sys/class/net/${nom}/operstate" 2>/dev/null); mode=$(cat "/sys/class/net/${nom}/bonding/mode" 2>/dev/null); mode=${mode%% *}
    groupe=$(awk -F': ' '/Active Aggregator Info/ { p = 1 } p && /Aggregator ID/ { print $2; exit }' "$f"); partenaire=$(awk -F': ' '/Partner Mac Address/ { print $2; exit }' "$f")
    n=0; ok=0; vitesses=""; coupees=""
    while IFS="$SEP" read -r carte lien vitesse echecs aggr; do
        [[ -z "$carte" ]] && continue
        n=$((n + 1)); hausse_de "${nom}/${carte}" "${echecs:-0}"
        (( hausse > 0 )) && comparer "$hausse" "$bascules" "" "${nom} : ${carte} coupée ${hausse} fois en ${fenetre} min"
        if [[ "$lien" != "up" ]]; then coupees+="${coupees:+, }${carte}"; continue; fi
        if [[ "$mode" == "802.3ad" && -n "$groupe" && "$aggr" != "$groupe" ]]; then signaler $WARNING "${nom} : ${carte} hors du groupe LACP actif, elle ne transporte rien"; continue; fi
        ok=$((ok + 1)); vitesses+="${vitesse}"$'\n'
    done < <(awk -F': ' -v s="$SEP" 'function rendre() { if (c != "") print c s l s v s e s a } /^Slave Interface/ { rendre(); c = $2; l = v = e = a = "" } c != "" && /^MII Status/ { l = $2 } c != "" && /^Speed/ { v = $2 } c != "" && /^Link Failure Count/ { e = $2 } c != "" && /^Aggregator ID/ { a = $2 } END { rendre() }' "$f")
    cartes=$((cartes + n)); actives=$((actives + ok))
    if (( ok == 0 )) || [[ "$etat_lien" == "down" ]]; then signaler $CRITICAL "${nom} : aucune carte active sur ${n}"; continue; fi
    if [[ -n "$minimum" ]]; then (( ok < ${minimum%.*} )) && signaler $WARNING "${nom} : ${ok} carte(s) active(s) pour ${minimum} exigée(s)${coupees:+, ${coupees} coupée(s)}"
    elif [[ -n "$coupees" ]]; then signaler $WARNING "${nom} : ${coupees} coupée(s), ${ok} carte(s) active(s) sur ${n}"
    elif (( n < 2 )); then signaler $WARNING "${nom} : une seule carte, aucune redondance"; fi
    [[ "$mode" == "802.3ad" && "$partenaire" == "00:00:00:00:00:00" ]] && signaler $WARNING "${nom} : aucun partenaire LACP, le commutateur n'est pas configuré"
    differentes=$(grep -v '^$' <<< "$vitesses" | sort -u | paste -sd'/'); [[ "$differentes" == */* && "$differentes" != *Unknown* ]] && signaler $WARNING "${nom} : débits différents (${differentes})"
done
enregistrer
mesure agregats "$total"
mesure cartes "$cartes"
mesure cartes_actives "$actives"
conclure "${total} agrégat(s), ${actives} carte(s) active(s) sur ${cartes}"
