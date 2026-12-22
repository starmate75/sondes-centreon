#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cpu_vole.sh
# Description : Mesure le temps processeur volé à une machine virtuelle par son
#               hyperviseur, signe d'un hôte surchargé ou d'un quota atteint
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_cpu_vole.sh [-w <n>] [-c <n>] [-f <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une machine virtuelle lente, avec un processeur à moitié libre : la réponse
# est souvent ici. Le temps volé est celui pendant lequel elle voulait calculer
# et où l'hyperviseur a servi quelqu'un d'autre. Chez un fournisseur cloud, il
# révèle aussi des crédits de calcul épuisés.
#
# VMware ne le transmet pas à l'invité : lire alors le CPU Ready côté vCenter.
# Un processeur qui ne demande rien ne se fait rien voler, d'où le rapport au
# temps réellement demandé.
#
# Contrôles :
#   - part du temps volé dans le temps demandé sur -f minutes ≥ -w / -c (défaut
#     5 / 15 %)
#   - moins de 1 % de processeur demandé : non jugé
#   - machine physique → OK, signalé ; VMware → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Mesure lissée sur une heure :
#   ./check_cpu_vole.sh -f 60 -w 3 -c 10
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_cpu_vole]=/usr/lib/nagios/plugins/check_cpu_vole.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

seuil_warning=5
seuil_critical=15
fenetre=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Temps volé avant WARNING, en % (défaut 5)
  -c  Temps volé avant CRITICAL, en % (défaut 15)
  -f  Période de mesure, en minutes (défaut 15)
AIDE
}

while getopts "w:c:f:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical fenetre; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Temps volé"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_cpu_vole_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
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

genre=$(systemd-detect-virt --vm 2>/dev/null)
if [[ "$genre" == "none" || -z "$genre" ]] && ! grep -qw hypervisor /proc/cpuinfo; then conclure "machine physique, sans objet"; fi
[[ "$genre" == "vmware" ]] && { echo "UNKNOWN - ${prefixe} : VMware ne transmet pas cette mesure à l'invité, lire le CPU Ready dans vCenter"; exit $UNKNOWN; }
read -r _ util nice sys inactif attente irq softirq vole _ < /proc/stat
hausse_de vole "$vole"; vole_h=$hausse
hausse_de demande "$((util + nice + sys + irq + softirq + vole))"; demande_h=$hausse
hausse_de total "$((util + nice + sys + inactif + attente + irq + softirq + vole))"; total_h=$hausse
enregistrer
(( total_h == 0 )) && conclure "référence enregistrée"
part=$(LC_ALL=C awk -v v="$vole_h" -v d="$demande_h" 'BEGIN { printf "%.1f", (d > 0 ? v * 100 / d : 0) }')
charge=$(LC_ALL=C awk -v d="$demande_h" -v t="$total_h" 'BEGIN { printf "%.1f", d * 100 / t }')
LC_ALL=C awk -v c="$charge" 'BEGIN { exit !(c >= 1) }' && comparer "$part" "$seuil_warning" "$seuil_critical" "${part} % du temps demandé volé par l'hyperviseur (${genre:-inconnu})"
mesure temps_vole "$part" "%" "$seuil_warning" "$seuil_critical"
mesure processeur_demande "$charge" "%"
conclure "${part} % du temps demandé volé, processeur demandé à ${charge} % (${genre:-hyperviseur inconnu})"
