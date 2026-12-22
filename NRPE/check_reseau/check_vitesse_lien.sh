#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vitesse_lien.sh
# Description : Vérifie la vitesse négociée des cartes réseau, le mode duplex
#               et les coupures de lien
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_vitesse_lien.sh [-i <valeur>] [-v <n>] [-b <n>]
#               [-f <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une paire abîmée dans un câble, et la carte à 1 Gbit/s négocie 100 Mbit/s :
# tout marche, dix fois moins vite, et la sauvegarde de nuit déborde sur la
# matinée. Aucune erreur n'est comptée, puisque le lien est parfait à cette
# vitesse.
#
# Contrôles :
#   - interface exigée absente ou sans lien → CRITICAL
#   - vitesse négociée sous -v, ou sous celle donnée avec -i (défaut 1000
#     Mbit/s) → WARNING
#   - demi-duplex → CRITICAL
#   - changements d'état du lien sur -f minutes ≥ -b (défaut 3) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Une carte 10 Gbit/s et une carte d'administration :
#   ./check_vitesse_lien.sh -i eno1=10000,eno2=1000
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_vitesse_lien]=/usr/lib/nagios/plugins/check_vitesse_lien.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

interfaces=""
vitesse=1000
coupures=3
fenetre=60

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -i  Interfaces à contrôler, séparées par des virgules, avec leur vitesse au
      besoin : eno1=10000 (défaut : cartes physiques activées)
  -v  Vitesse minimale en Mbit/s (défaut 1000)
  -b  Changements d'état du lien sur la période avant WARNING (défaut 3)
  -f  Période examinée, en minutes (défaut 60)
AIDE
}

while getopts "i:v:b:f:h" opt; do
    case $opt in
        i) interfaces="$OPTARG" ;;
        v) vitesse="$OPTARG" ;;
        b) coupures="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in vitesse coupures fenetre; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Vitesse des liens"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_vitesse_lien_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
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

total=0; detail=""
if [[ -n "$interfaces" ]]; then liste=${interfaces//,/ }
else
    liste=""
    for d in /sys/class/net/*/device; do
        n=${d%/device}; n=${n##*/}; [[ -e "$d" && ! -d "/sys/class/net/${n}/wireless" ]] && (( $(cat "/sys/class/net/${n}/flags") & 1 )) && liste+=" ${n}"
    done
fi
for e in $liste; do
    n=${e%%=*}; voulue=${vitesse%.*}; [[ "$e" == *=* ]] && voulue=${e#*=}; rep="/sys/class/net/${n}"
    [[ -e "$rep" ]] || { signaler $CRITICAL "${n} absente"; continue; }
    [[ "$voulue" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Vitesse illisible pour ${n} : ${voulue}"; exit $UNKNOWN; }
    total=$((total + 1)); hausse_de "$n" "$(cat "${rep}/carrier_changes" 2>/dev/null || echo 0)"
    comparer "$hausse" "$coupures" "" "${n} : ${hausse} changements d'état du lien en ${fenetre} min"
    if [[ "$(cat "${rep}/carrier" 2>/dev/null)" != "1" ]]; then if [[ -n "$interfaces" ]]; then signaler $CRITICAL "${n} sans lien"; else signaler $WARNING "${n} activée mais sans lien"; fi; continue; fi
    lue=$(cat "${rep}/speed" 2>/dev/null); mode=$(cat "${rep}/duplex" 2>/dev/null)
    if [[ ! "$lue" =~ ^[1-9][0-9]*$ ]]; then detail+="${detail:+, }${n} vitesse inconnue (carte virtuelle)"; continue; fi
    (( lue < voulue )) && signaler $WARNING "${n} négociée à ${lue} Mbit/s au lieu de ${voulue}"
    [[ "$mode" == "half" ]] && signaler $CRITICAL "${n} en demi-duplex, l'autre extrémité est réglée à la main"
    detail+="${detail:+, }${n} à ${lue} Mbit/s"; mesure "vitesse_${n}" "$lue" "" "${voulue}:"
done
enregistrer
(( total > 0 || ${#problemes[@]} > 0 )) || { echo "UNKNOWN - ${prefixe} : aucune carte physique activée"; exit $UNKNOWN; }
mesure interfaces "$total"
conclure "${detail}"
