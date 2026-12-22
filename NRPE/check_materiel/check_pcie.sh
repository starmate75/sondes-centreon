#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_pcie.sh
# Description : Repère les cartes PCI Express qui ne tournent pas à leur
#               vitesse, et les erreurs de liaison remontées par le noyau
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_pcie.sh [-E <valeur>] [-f <n>] [-w <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une carte 25 Gb/s ou un disque NVMe mal enfoncé, branché sur le mauvais
# connecteur ou derrière une nappe fatiguée négocie moins de voies. Il
# fonctionne, à la moitié ou au quart de son débit.
#
# Beaucoup de cartes graphiques baissent leur vitesse au repos pour économiser
# : seul leur nombre de voies est jugé.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - liaison avec moins de voies que la carte et son connecteur n'en
#     permettent → WARNING
#   - vitesse inférieure à celle que les deux côtés savent tenir → WARNING,
#     sauf cartes graphiques et liaisons en veille
#   - erreurs PCIe non corrigées sur -f minutes → CRITICAL ; corrigées ≥ -w
#     (défaut 10) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Ignorer une carte branchée exprès en x4 :
#   ./check_pcie.sh -E '^03:00.0'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_pcie]=/usr/bin/sudo /usr/lib/nagios/plugins/check_pcie.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

exclusion=""
fenetre=1440
seuil_warning=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -E  Expression régulière des cartes à ignorer (adresse ou nom)
  -f  Période de comptage des erreurs, en minutes (défaut 1440)
  -w  Erreurs corrigées sur la période avant WARNING (défaut 10)
AIDE
}

while getopts "E:f:w:h" opt; do
    case $opt in
        E) exclusion="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in fenetre seuil_warning; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v lspci >/dev/null 2>&1 || { echo "UNKNOWN - lspci introuvable"; exit $UNKNOWN; }

prefixe="PCI Express"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_pcie_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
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

exiger_root
racine=/sys/bus/pci/devices
total=0; lentes=0; corrigees=0; graves=0
vitesse() { cat "$1" 2>/dev/null | awk '{ print $1 + 0 }'; }
for d in "${racine}"/*; do
    [[ -r "${d}/current_link_width" && -r "${d}/max_link_width" ]] || continue
    voies=$(cat "${d}/current_link_width" 2>/dev/null); possibles=$(cat "${d}/max_link_width" 2>/dev/null)
    [[ "$voies" =~ ^[0-9]+$ && "$voies" != "0" && "$possibles" =~ ^[0-9]+$ && "$possibles" != "255" ]] || continue
    adresse=${d##*/}; classe=$(cat "${d}/class" 2>/dev/null)
    # Les ports et ponts sont vus à travers la carte qu'ils portent
    [[ "$classe" == 0x0604* ]] && continue
    amont=$(readlink -f "$d"); amont=${amont%/*}
    nom=$(lspci -s "$adresse" 2>/dev/null | cut -d' ' -f2- | sed 's/^[^:]*: //' | cut -c1-60)
    [[ -n "$exclusion" && ( "${adresse#0000:}" =~ $exclusion || "$nom" =~ $exclusion ) ]] && continue
    total=$((total + 1))
    if [[ -r "${amont}/max_link_width" ]]; then p=$(cat "${amont}/max_link_width"); (( p > 0 && p < possibles )) && possibles=$p; fi
    (( voies < possibles )) && { lentes=$((lentes + 1)); signaler $WARNING "${adresse#0000:} ${nom} : x${voies} au lieu de x${possibles}"; }
    v=$(vitesse "${d}/current_link_speed"); vm=$(vitesse "${d}/max_link_speed"); va=$(vitesse "${amont}/max_link_speed")
    [[ -n "$va" && "$va" != 0 ]] && vm=$(LC_ALL=C awk -v a="$vm" -v b="$va" 'BEGIN { print (a < b ? a : b) }')
    if [[ "$classe" != 0x03* && "$(cat "${d}/power/runtime_status" 2>/dev/null)" != "suspended" ]] && LC_ALL=C awk -v a="$v" -v b="$vm" 'BEGIN { exit !(a > 0 && a < b) }'; then
        lentes=$((lentes + 1)); signaler $WARNING "${adresse#0000:} ${nom} : ${v} GT/s au lieu de ${vm}"
    fi
    if [[ -r "${d}/aer_dev_correctable" ]]; then
        # La dernière ligne, TOTAL_ERR_…, additionne les précédentes
        ce=$(awk '/^TOTAL/ { print $2 }' "${d}/aer_dev_correctable" 2>/dev/null); ue=$(cat "${d}/aer_dev_fatal" "${d}/aer_dev_nonfatal" 2>/dev/null | awk '/^TOTAL/ { s += $2 } END { print s + 0 }')
        hausse_de "c${adresse}" "${ce:-0}"; corrigees=$((corrigees + hausse)); comparer "$hausse" "$seuil_warning" "" "${adresse#0000:} ${nom} : ${hausse} erreur(s) de liaison corrigée(s) en ${fenetre} min"
        hausse_de "g${adresse}" "${ue:-0}"; graves=$((graves + hausse)); (( hausse > 0 )) && signaler $CRITICAL "${adresse#0000:} ${nom} : ${hausse} erreur(s) de liaison non corrigée(s)"
    fi
done
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucune carte PCI Express lisible"; exit $UNKNOWN; }
enregistrer
mesure cartes "$total"
mesure liaisons_reduites "$lentes" "" 1
mesure erreurs_corrigees "$corrigees" "" "$seuil_warning"
mesure erreurs_graves "$graves" "" "" 1
conclure "${total} carte(s), toutes à leur vitesse, aucune erreur de liaison"
