#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rtpengine.sh
# Description : Surveille le relais audio rtpengine : sessions, ports restants,
#               appels refusés et appels muets d'un côté
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_rtpengine.sh <ip> [-p <n>] [-w <n>] [-c <n>] [-s <n>]
#               [-f <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le SIP peut marcher et le téléphone sonner pendant que le son ne passe plus :
# seul le relais audio le sait.
#
# Option listen-cli de rtpengine ; il n'écoute par défaut que sur 127.0.0.1, la
# sonde se lance alors par NRPE.
#
# Contrôles :
#   - rtpengine injoignable → CRITICAL
#   - Ports audio utilisés, par interface, et sessions si un maximum est réglé
#   - Appels refusés sur la fenêtre → CRITICAL
#   - Appels muets d'un côté, sur la fenêtre
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_rtpengine.sh 192.0.2.10
#
#   Sur la machine elle-même :
#   ./check_rtpengine.sh 127.0.0.1
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_rtpengine.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=9900
ports_warn=75
ports_crit=90
sens_warn=5
fenetre=15
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur rtpengine (premier argument)
  -p  Port (défaut 9900)
  -w  Ports audio ou sessions utilisés en %, WARNING (défaut 75)
  -c  Ports audio ou sessions utilisés en %, CRITICAL (défaut 90)
  -s  Appels dont le son ne passait que dans un sens, sur la fenêtre, WARNING
      (défaut 5)
  -f  Fenêtre d'observation des compteurs en minutes (défaut 15)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:w:c:s:f:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        w) ports_warn="$OPTARG" ;;
        c) ports_crit="$OPTARG" ;;
        s) sens_warn="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port ports_warn ports_crit sens_warn fenetre delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v timeout >/dev/null 2>&1 || { echo "UNKNOWN - timeout introuvable"; exit $UNKNOWN; }

prefixe="rtpengine ${hote}"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_rtpengine_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
premier_releve=""
[[ -s "$fichier_etat" ]] || premier_releve="premier relevé, hausses connues au prochain passage"

# Part de $1 dans $2, en pourcentage à une décimale
pourcent() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", (b > 0) ? a * 100 / b : 0 }'
}

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Interroge une route et range le corps dans la variable nommée $2 ; code HTTP
# dans code_http. Appelée hors sous-shell pour que ses exit terminent la sonde.
# $3 : codes HTTP tolérés en plus de 200 ; ensuite : arguments curl
appel() {
    local contenu_appel retour_appel reste_appel=$((BUDGET - SECONDS))
    (( reste_appel < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    (( reste_appel > delai )) && reste_appel=$delai
    contenu_appel=$(curl -s -S --max-time "$reste_appel" "${options_curl[@]}" -w '\n%{http_code}' "${@:4}" "${base_url}$1" 2>&1)
    retour_appel=$?
    if (( retour_appel != 0 )); then
        echo "CRITICAL - ${prefixe} : injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $CRITICAL
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), authentification exigée"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, port, chemin ou version à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $CRITICAL ;;
    esac
}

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
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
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

# Pose une question à la console ; $1 : variable, ensuite la question
demander() {
    local texte_lu
    texte_lu=$(QUESTION="${*:2}" timeout "$delai" bash -c 'exec 3<>"/dev/tcp/$1/$2" && printf "%s\n" "$QUESTION" >&3 && cat <&3' _ "$hote" "$port" 2>/dev/null)
    [[ -z "$texte_lu" ]] && { echo "CRITICAL - ${prefixe} : console muette sur le port ${port}"; exit $CRITICAL; }
    printf -v "$1" '%s' "$texte_lu"
}
# Valeur qui suit un libellé ; $1 : texte, $2 : libellé
valeur() { awk -v l="$2" 'index($0, l) { sub(/.*:/, ""); gsub(/[^0-9.]/, ""); print; exit }' <<< "$1"; }
demander totaux list totals
demander reseau list interfaces
demander plafond list maxsessions
sessions=$(valeur "$totaux" "Total sessions"); refuses=$(valeur "$totaux" "Total rejected sessions"); muets=$(valeur "$totaux" "1-way streams")
[[ "$sessions" =~ ^[0-9]+$ ]] || lecture_ratee
texte="${sessions} session(s)"
mesure sessions "$sessions"
maximum=$(valeur "$plafond" "Maximum sessions")
if [[ "$maximum" =~ ^[0-9]+$ && "$plafond" != *"-1"* ]] && (( maximum > 0 )); then
    part=$(pourcent "$sessions" "$maximum")
    comparer "$part" "$ports_warn" "$ports_crit" "${sessions} sessions sur ${maximum} permises"
    mesure sessions_part "$part" % "$ports_warn" "$ports_crit"
    texte+=" sur ${maximum}"
fi
interfaces=0
while IFS="$SEP" read -r nom utilises total; do
    [[ -z "$nom" ]] && continue
    interfaces=$((interfaces + 1))
    (( total == 0 )) && continue
    part=$(pourcent "$utilises" "$total")
    comparer "$part" "$ports_warn" "$ports_crit" "${nom} : ${utilises} ports audio pris sur ${total}"
    mesure "ports_${nom}" "$part" % "$ports_warn" "$ports_crit"
    texte+=", ${nom} : ${part} % des ports"
done < <(awk -v s="$SEP" '/^Interface/ { split($0, m, "\047"); n = m[2] " " m[4] } /Ports used:/ { sub(/.*Ports used:/, ""); gsub(/[^0-9.\/]/, " "); split($0, p, "/"); split(p[2], t, " "); print n s p[1] + 0 s t[1] + 0 }' <<< "$reseau")
(( interfaces == 0 )) && signaler $UNKNOWN "aucune interface audio lue"
if [[ -n "$refuses" ]]; then
    hausse_de refuses "$refuses"
    comparer "$hausse" "" 1 "${hausse} appel(s) refusé(s) en ${fenetre} min"
    mesure appels_refuses "$hausse"
fi
if [[ -n "$muets" ]]; then
    hausse_de muets "$muets"
    comparer "$hausse" "$sens_warn" "" "${hausse} appel(s) au son à sens unique en ${fenetre} min"
    mesure appels_sens_unique "$hausse" "" "$sens_warn"
fi
enregistrer
conclure "$texte"
