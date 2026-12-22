#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_files_ecoute.sh
# Description : Détecte les services qui n'acceptent pas assez vite leurs
#               connexions : file d'écoute pleine et connexions refusées par le
#               noyau
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_files_ecoute.sh [-w <n>] [-f <n>] [-r <n>] [-R <n>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le serveur est joignable, le service tourne, et un client sur vingt attend
# trois secondes avant d'être servi. Sa file d'écoute est pleine : le noyau a
# jeté la demande, le client a recommencé. Le backlog demandé par l'application
# est plafonné en silence par net.core.somaxconn.
#
# Contrôles :
#   - file d'une socket en écoute remplie à ≥ -w % (défaut 70) → WARNING, avec
#     le port
#   - connexions refusées (ListenOverflows, ListenDrops) sur -f minutes ≥ -r /
#     -R (défaut 1 / 100)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur web exposé, où quelques refus sont tolérés :
#   ./check_files_ecoute.sh -r 50 -R 5000
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_files_ecoute]=/usr/lib/nagios/plugins/check_files_ecoute.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

seuil_warning=70
fenetre=15
refus=1
refus_critique=100
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Remplissage d'une file avant WARNING, en % (défaut 70)
  -f  Période examinée pour les refus, en minutes (défaut 15)
  -r  Connexions refusées sur la période avant WARNING (défaut 1)
  -R  Connexions refusées sur la période avant CRITICAL (défaut 100)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "w:f:r:R:t:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        r) refus="$OPTARG" ;;
        R) refus_critique="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning fenetre refus refus_critique delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v ss >/dev/null 2>&1 || { echo "UNKNOWN - ss introuvable"; exit $UNKNOWN; }

prefixe="Files d'écoute"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_files_ecoute_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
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

executer ecoutes ss -Hltn
total=0; pire=0; pire_nom=""
while read -r _ attente longueur adresse _; do
    [[ "$longueur" =~ ^[0-9]+$ ]] || continue
    total=$((total + 1)); (( longueur > 0 )) || continue
    part=$((attente * 100 / longueur)); (( part > pire )) && { pire=$part; pire_nom=$adresse; }
    comparer "$part" "$seuil_warning" "" "${adresse} : ${attente} connexion(s) en attente pour ${longueur} places"
done <<< "$ecoutes"
read -r debordements abandons < <(awk '/^TcpExt:/ { if (!n) { for (i = 1; i <= NF; i++) c[$i] = i; n = 1 } else print $(c["ListenOverflows"]), $(c["ListenDrops"]) }' /proc/net/netstat)
[[ -n "$debordements" ]] || { echo "UNKNOWN - ${prefixe} : compteurs illisibles dans /proc/net/netstat"; exit $UNKNOWN; }
hausse_de debordements "$debordements"; debordes=$hausse
hausse_de abandons "$abandons"; perdus=$(( hausse > debordes ? hausse : debordes ))
enregistrer
comparer "$perdus" "$refus" "$refus_critique" "${perdus} connexion(s) refusée(s) en ${fenetre} min, dont ${debordes} par file pleine"
mesure ecoutes "$total"
mesure remplissage_maximal "$pire" "%" "$seuil_warning"
mesure connexions_refusees "$perdus" "" "$refus" "$refus_critique"
conclure "${total} port(s) en écoute, aucune connexion refusée en ${fenetre} min, file la plus remplie à ${pire} %${pire_nom:+ (${pire_nom})}"
