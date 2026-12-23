#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_teleinfo_linky.sh
# Description : Lit la télé-information d'un compteur Linky branché en USB :
#               puissance appelée, dépassement, coupure et tarif en cours
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_teleinfo_linky.sh [-p <valeur>] [-m <valeur>] [-w <n>]
#               [-c <n>] [-e <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le Linky coupe dès que l'abonnement est dépassé, sans délai comme les anciens
# disjoncteurs. Sa prise de télé-information donne la puissance en direct : de
# quoi être prévenu avant la coupure.
#
# Le compte doit appartenir au groupe dialout. Le mode du compteur (historique
# d'origine, ou standard) se change auprès du fournisseur.
#
# Contrôles :
#   - Port absent → UNKNOWN ; aucune trame → CRITICAL, module débranché ou
#     compteur hors tension
#   - Trames reçues mais toutes fausses → UNKNOWN : câblage ou mode à revoir
#   - Puissance appelée, en part de l'abonnement ; dépassement annoncé par le
#     compteur → CRITICAL
#   - Organe de coupure ouvert (mode standard) → CRITICAL
#   - Tarif en cours et couleur Tempo du lendemain → dits dans la sortie
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Compteur passé en mode standard, module sur un port GPIO :
#   ./check_teleinfo_linky.sh -m standard -p /dev/ttyAMA0
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_teleinfo_linky]=/usr/lib/nagios/plugins/check_teleinfo_linky.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

port="/dev/ttyUSB0"
mode="auto"
puissance_warn=80
puissance_crit=95
ecoute=5

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Port série du module de télé-information (défaut /dev/ttyUSB0)
  -m  Mode du compteur : historique, standard ou auto (défaut auto)
  -w  Puissance appelée en % de l'abonnement, WARNING (défaut 80)
  -c  Puissance appelée en % de l'abonnement, CRITICAL (défaut 95)
  -e  Durée de lecture du port par mode en secondes (défaut 5)
AIDE
}

while getopts "p:m:w:c:e:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        w) puissance_warn="$OPTARG" ;;
        c) puissance_crit="$OPTARG" ;;
        e) ecoute="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in puissance_warn puissance_crit ecoute; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in stty timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Linky"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Part de $1 dans $2, en pourcentage à une décimale
pourcent() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", (b > 0) ? a * 100 / b : 0 }'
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
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
}

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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

[[ -e "$port" ]] || { echo "UNKNOWN - ${prefixe} : ${port} absent"; exit $UNKNOWN; }
[[ -r "$port" ]] || { echo "UNKNOWN - ${prefixe} : ${port} illisible par $(id -un) (groupe dialout)"; exit $UNKNOWN; }
# Rend « étiquette <US> valeur » pour la dernière trame complète, chaque ligne
# vérifiée par sa somme de contrôle ; la première ligne donne le mode et les rejets
decoder_trame() {
    LC_ALL=C awk -v s="$SEP" '
        BEGIN { for (i = 1; i < 128; i++) ord[sprintf("%c", i)] = i; RS = "\003" }
        function somme(t,   i, n) { n = 0; for (i = 1; i <= length(t); i++) n += ord[substr(t, i, 1)]; return sprintf("%c", n % 64 + 32) }
        !/\002/ { next }
        {
            sub(/^.*\002/, ""); n = split($0, ligne, "\r"); bons = 0; faux = 0; sortie = ""; mode = "historique"
            for (k = 1; k <= n; k++) {
                l = ligne[k]; gsub(/\n/, "", l)
                if (length(l) < 4) continue
                cle = substr(l, length(l), 1)
                if (index(l, "\t")) {
                    mode = "standard"; corps = substr(l, 1, length(l) - 1)
                    if (somme(corps) != cle) { faux++; continue }
                    m = split(corps, champ, "\t"); valeur = champ[m - 1]; etiquette = champ[1]
                } else {
                    corps = substr(l, 1, length(l) - 2)
                    if (somme(corps) != cle) { faux++; continue }
                    i = index(corps, " "); etiquette = substr(corps, 1, i - 1); valeur = substr(corps, i + 1)
                }
                gsub(/^ +| +$/, "", valeur)
                sortie = sortie etiquette s valeur "\n"; bons++
            }
            if (bons > 0 || derniere == "") derniere = mode s bons s faux "\n" sortie
        }
        END { printf "%s", derniere }'
}
trame=""; octets_lus=0
essais=("$mode")
[[ "$mode" == "auto" ]] && essais=(historique standard)
for essai in "${essais[@]}"; do
    case $essai in
        historique) vitesse=1200 ;;
        standard) vitesse=9600 ;;
        *) echo "UNKNOWN - Mode attendu : historique, standard ou auto"; exit $UNKNOWN ;;
    esac
    stty -F "$port" "$vitesse" cs7 parenb -parodd -cstopb raw -echo clocal cread -crtscts 2>/dev/null
    brut=$(timeout "${ecoute%.*}" cat "$port" 2>/dev/null | tr -d '\000')
    octets_lus=$((octets_lus + ${#brut}))
    # Ce qui suit la dernière fin de trame est coupé par l'arrêt de la lecture
    trame=""
    [[ "$brut" == *$'\003'* ]] && trame=$(decoder_trame <<< "${brut%$'\003'*}")
    IFS="$SEP" read -r mode_lu bons faux <<< "${trame%%$'\n'*}"
    (( ${bons:-0} > 0 )) && break
done
if (( ${bons:-0} == 0 )); then
    if (( octets_lus == 0 )); then echo "CRITICAL - ${prefixe} : aucune donnée sur ${port}, module débranché ou compteur hors tension"; exit $CRITICAL; fi
    echo "UNKNOWN - ${prefixe} : ${octets_lus} octets reçus sur ${port} mais aucune trame valable (câblage, ou mode à forcer par -m)"
    exit $UNKNOWN
fi
valeur() { awk -F"$SEP" -v e="$1" '$1 == e { print $2; exit }' <<< "$trame"; }
# Entier sans zéros de tête, vide si l'étiquette est absente
entier() { local n; n=$(valeur "$1"); [[ "$n" =~ ^[0-9]+$ ]] && echo "$((10#$n))"; }

complement=""
if [[ "$mode_lu" == "standard" ]]; then
    puissance=$(entier SINSTS); abonnement=$(entier PREF); [[ -n "$abonnement" ]] && abonnement=$((abonnement * 1000))
    tarif=$(valeur LTARF); index_total=$(entier EAST); injectee=$(entier SINSTI)
    registre=$(valeur STGE)
    if [[ "$registre" =~ ^[0-9A-Fa-f]{8}$ ]]; then
        registre=$((16#$registre))
        (( (registre >> 1 & 7) != 0 )) && signaler $CRITICAL "organe de coupure ouvert, plus de courant en aval"
        (( registre >> 7 & 1 )) && signaler $CRITICAL "puissance souscrite dépassée, signalé par le compteur"
        (( registre >> 6 & 1 )) && signaler $WARNING "surtension sur une phase"
        couleurs=("" bleu blanc rouge)
        demain=${couleurs[$((registre >> 26 & 3))]}
        [[ -n "$demain" ]] && complement=", demain ${demain}"
    fi
    [[ -n "$injectee" && "$injectee" -gt 0 ]] && { mesure puissance_injectee "$injectee" VA; complement+=", ${injectee} VA injectés"; }
else
    puissance=$(entier PAPP); abonnement=$(entier ISOUSC); [[ -n "$abonnement" ]] && abonnement=$((abonnement * 200))
    # En triphasé, l'abonnement annoncé est celui d'une phase
    [[ -n "$(valeur IINST1)" && -n "$abonnement" ]] && abonnement=$((abonnement * 3))
    tarif=$(valeur PTEC); tarif=${tarif//./}
    index_total=0
    for compteur in BASE HCHC HCHP EJPHN EJPHPM BBRHCJB BBRHPJB BBRHCJW BBRHPJW BBRHCJR BBRHPJR; do lu=$(entier "$compteur"); index_total=$((index_total + ${lu:-0})); done
    for alerte in ADPS ADIR1 ADIR2 ADIR3; do
        [[ -n "$(valeur "$alerte")" ]] && signaler $CRITICAL "dépassement annoncé par le compteur ($(entier "$alerte") A)"
    done
    case $(valeur DEMAIN) in BLEU) complement=", demain bleu" ;; BLAN) complement=", demain blanc" ;; ROUG) complement=", demain rouge" ;; esac
fi
[[ -z "$puissance" ]] && { echo "UNKNOWN - ${prefixe} : trame sans puissance apparente"; exit $UNKNOWN; }
mesure puissance "$puissance" VA
if [[ -n "$abonnement" && "$abonnement" -gt 0 ]]; then
    part=$(pourcent "$puissance" "$abonnement")
    comparer "$part" "$puissance_warn" "$puissance_crit" "${puissance} VA appelés sur ${abonnement}, soit ${part} %"
    mesure part_abonnement "$part" % "$puissance_warn" "$puissance_crit"
fi
[[ -n "$index_total" && "$index_total" -gt 0 ]] && mesure energie "$index_total" c
(( faux > bons )) && signaler $WARNING "${faux} lignes fausses sur $((bons + faux)), liaison parasitée"
conclure "${puissance} VA appelés${abonnement:+ sur ${abonnement}}, mode ${mode_lu}${tarif:+, tarif ${tarif}}${complement}"
