#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_retransmissions_tcp.sh
# Description : Mesure la part de segments TCP renvoyés par un serveur, signe
#               de pertes sur son réseau, et les échecs de connexion
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_retransmissions_tcp.sh [-w <n>] [-c <n>] [-m <n>]
#               [-f <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le ping ne perd rien, l'interface ne compte aucune erreur, et pourtant les
# transferts rament. TCP, lui, sait ce qui n'est pas arrivé : il le renvoie.
# Au-delà de 1 ou 2 %, le débit s'effondre ; un lien saturé, un commutateur aux
# tampons trop courts, ou un pare-feu qui jette, bien plus loin que la carte du
# serveur.
#
# Contrôles :
#   - segments retransmis ≥ -w / -c % des segments émis sur -f minutes (défaut
#     2 / 10), à partir de -m segments
#   - connexions sortantes en échec et sommes de contrôle fausses : mesurées,
#     non jugées
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur peu sollicité, sur une heure :
#   ./check_retransmissions_tcp.sh -f 60 -m 2000
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_retransmissions_tcp]=/usr/lib/nagios/plugins/check_retransmissions_tcp.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

seuil_warning=2
seuil_critical=10
minimum=10000
fenetre=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Segments retransmis avant WARNING, en % (défaut 2)
  -c  Segments retransmis avant CRITICAL, en % (défaut 10)
  -m  Segments émis sur la période en dessous desquels la part n'est pas jugée
      (défaut 10000)
  -f  Période examinée, en minutes (défaut 15)
AIDE
}

while getopts "w:c:m:f:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        m) minimum="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical minimum fenetre; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Retransmissions TCP"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_retransmissions_tcp_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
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

lignes=$(awk '/^Tcp:/ { if (!n) { for (i = 1; i <= NF; i++) c[$i] = i; n = 1 } else print $(c["OutSegs"]), $(c["RetransSegs"]), $(c["AttemptFails"]), $(c["InErrs"]) }' /proc/net/snmp)
read -r emis renvoyes rates errones <<< "$lignes"
[[ "$emis" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - ${prefixe} : compteurs illisibles dans /proc/net/snmp"; exit $UNKNOWN; }
hausse_de emis "$emis"; emis=$hausse
hausse_de renvoyes "$renvoyes"; renvoyes=$hausse
hausse_de rates "$rates"; rates=$hausse
hausse_de errones "$errones"; errones=$hausse
enregistrer
part=$(LC_ALL=C awk -v e="$emis" -v r="$renvoyes" 'BEGIN { printf "%.2f", (e > 0 ? r * 100 / e : 0) }')
(( emis >= ${minimum%.*} )) && comparer "$part" "$seuil_warning" "$seuil_critical" "${part} % de segments retransmis en ${fenetre} min (${renvoyes} sur ${emis})"
mesure segments_emis "$emis"
mesure retransmissions "$part" "%" "$seuil_warning" "$seuil_critical"
mesure connexions_echouees "$rates"
mesure sommes_fausses "$errones"
conclure "${part} % de segments retransmis en ${fenetre} min (${renvoyes} sur ${emis})$( (( emis < ${minimum%.*} )) && echo ", trop peu de trafic pour juger")"
