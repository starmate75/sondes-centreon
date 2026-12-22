#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_memoire_ecc.sh
# Description : Compte les erreurs de mémoire vive corrigées et non corrigées
#               par l'ECC, et nomme la barrette à remplacer
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_memoire_ecc.sh [-f <n>] [-w <n>] [-c <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'ECC corrige une erreur d'un bit sans que personne le sache. Une barrette
# qui en corrige cent par jour en laissera bientôt passer une de deux bits, et
# la machine s'arrêtera net.
#
# Lecture des compteurs EDAC du noyau : aucun outil constructeur. Une carte
# dont le micrologiciel garde ces erreurs pour lui (certains serveurs HPE et
# Dell) n'y publie rien ; c'est alors à la carte de gestion de les donner.
#
# Contrôles :
#   - erreurs corrigées en -f minutes ≥ -w / -c (défaut 1 / 100)
#   - erreur non corrigée depuis le démarrage → CRITICAL
#   - aucun contrôleur EDAC → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tolérer une erreur isolée par jour :
#   ./check_memoire_ecc.sh -w 5
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_memoire_ecc]=/usr/lib/nagios/plugins/check_memoire_ecc.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

fenetre=1440
seuil_warning=1
seuil_critical=100

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -f  Période de comptage, en minutes (défaut 1440)
  -w  Erreurs corrigées sur la période avant WARNING (défaut 1)
  -c  Erreurs corrigées sur la période avant CRITICAL (défaut 100)
AIDE
}

while getopts "f:w:c:h" opt; do
    case $opt in
        f) fenetre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in fenetre seuil_warning seuil_critical; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Mémoire ECC"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_memoire_ecc_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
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

racine=/sys/devices/system/edac/mc
total=0; corrigees=0; graves=0; hausse_totale=0
for mc in "${racine}"/mc[0-9]*; do
    [[ -r "${mc}/ce_count" ]] || continue
    total=$((total + 1)); numero=${mc##*/}
    ce=$(cat "${mc}/ce_count"); ue=$(cat "${mc}/ue_count" 2>/dev/null)
    corrigees=$((corrigees + ce)); graves=$((graves + ${ue:-0}))
    # Barrettes en cause : « dimm » sur les noyaux récents, « rank » sur certains pilotes
    coupables=""
    for d in "${mc}"/dimm[0-9]* "${mc}"/rank[0-9]*; do
        [[ -r "${d}/dimm_ce_count" ]] || continue
        n=$(( $(cat "${d}/dimm_ce_count") + $(cat "${d}/dimm_ue_count" 2>/dev/null || echo 0) )); (( n > 0 )) || continue
        nom=$(cat "${d}/dimm_label" 2>/dev/null); [[ -z "${nom// /}" ]] && nom="${d##*/} ($(cat "${d}/dimm_location" 2>/dev/null | sed 's/ *$//'))"
        coupables+="${coupables:+, }${nom} : ${n}"
    done
    hausse_de "$numero" "$ce"; hausse_totale=$((hausse_totale + hausse))
    comparer "$hausse" "$seuil_warning" "$seuil_critical" "${hausse} erreur(s) corrigée(s) en ${fenetre} min sur ${numero}${coupables:+ (depuis le démarrage : ${coupables})}"
    (( ${ue:-0} > 0 )) && signaler $CRITICAL "${ue} erreur(s) non corrigée(s) sur ${numero}${coupables:+ (${coupables})}"
done
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun contrôleur mémoire suivi par le noyau (mémoire sans ECC, machine virtuelle ou pilote EDAC absent)"; exit $UNKNOWN; }
enregistrer
mesure controleurs "$total"
mesure erreurs_corrigees_periode "$hausse_totale" "" "$seuil_warning" "$seuil_critical"
mesure erreurs_corrigees "$corrigees"
mesure erreurs_non_corrigees "$graves" "" "" 1
conclure "${total} contrôleur(s) mémoire, ${corrigees} erreur(s) corrigée(s) depuis le démarrage, aucune nouvelle"
