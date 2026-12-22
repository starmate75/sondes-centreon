#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_bridage.sh
# Description : Détecte les conteneurs Docker freinés par leurs propres limites
#               : processeur bridé et mémoire au plafond, alors que l'hôte est
#               au repos
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_docker_bridage.sh [-f <n>] [-w <n>] [-c <n>]
#               [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une limite --cpus gèle le conteneur jusqu'à la période de 100 ms suivante dès
# qu'il a consommé sa part. docker stats affiche une consommation modeste,
# l'application répond lentement. Seul le noyau compte ces gels.
#
# Une limite de mémoire atteinte ne tue pas tout de suite : le noyau vide
# d'abord les caches du conteneur, qui passe son temps à relire le disque.
#
# Droits : groupe docker, ou exécution par sudo
#
# Contrôles :
#   - périodes bridées sur la fenêtre ≥ -w / -c (défaut 25 / 75 %), à partir de
#     300 périodes
#   - limite de mémoire atteinte au moins 100 fois sur la fenêtre → WARNING
#   - premier passage : mémorisation des compteurs, aucun jugement
#   - cgroup v2 exigé (UNKNOWN sinon)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Conteneur de calcul volontairement bridé :
#   ./check_docker_bridage.sh -E '^calcul-'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_docker_bridage]=/usr/lib/nagios/plugins/check_docker_bridage.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

fenetre=15
seuil_warning=25
seuil_critical=75
exclusion=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -f  Fenêtre d'observation, en minutes (défaut 15)
  -w  Périodes CPU bridées avant WARNING, en % (défaut 25)
  -c  Périodes CPU bridées avant CRITICAL, en % (défaut 75)
  -E  Expression régulière des conteneurs à ignorer
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "f:w:c:E:t:h" opt; do
    case $opt in
        f) fenetre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in fenetre seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in docker jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Bridage Docker"
etat=$OK
problemes=()
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_docker_bridage_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
premier_releve=""
[[ -s "$fichier_etat" ]] || premier_releve="premier relevé, hausses connues au prochain passage"

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Interroge le démon Docker et range la réponse dans la variable nommée $1 ;
# ensuite : arguments de docker. Appelée hors sous-shell pour que ses exit
# terminent la sonde
lire_docker() {
    local contenu_lu retour_lu
    contenu_lu=$(timeout "$delai" docker "${@:2}" 2>&1)
    retour_lu=$?
    if (( retour_lu == 0 )); then
        printf -v "$1" '%s' "$contenu_lu"
        return 0
    fi
    (( retour_lu == 124 )) && { echo "CRITICAL - ${prefixe} : démon Docker sans réponse en ${delai} s"; exit $CRITICAL; }
    contenu_lu=$(tail -1 <<< "$contenu_lu" | tr '|' '/' | cut -c1-160)
    case $contenu_lu in
        *"permission denied"*) echo "UNKNOWN - ${prefixe} : $(id -un) n'a pas accès au démon Docker (groupe docker ou sudo)"; exit $UNKNOWN ;;
        *"annot connect"*|*"failed to connect"*) echo "CRITICAL - ${prefixe} : démon Docker arrêté ou injoignable"; exit $CRITICAL ;;
    esac
    echo "UNKNOWN - ${prefixe} : docker $2 a échoué (${contenu_lu})"
    exit $UNKNOWN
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
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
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

[[ -f /sys/fs/cgroup/cgroup.controllers ]] || { echo "UNKNOWN - ${prefixe} : hôte en cgroup v1, compteurs non disponibles"; exit $UNKNOWN; }
lire_docker identifiants ps -q --no-trunc
[[ -z "$identifiants" ]] && conclure "aucun conteneur en marche"
mapfile -t liste <<< "$identifiants"
lire_docker conteneurs inspect "${liste[@]}"
total=0; maximum=0; illisibles=0
while IFS="$SEP" read -r nom identifiant pid; do
    [[ -z "$nom" || "$pid" == "0" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    racine="/sys/fs/cgroup$(awk -F: '$1 == 0 { print $3 }' "/proc/${pid}/cgroup" 2>/dev/null)"
    [[ -r "${racine}/cpu.stat" ]] || { illisibles=$((illisibles + 1)); continue; }
    total=$((total + 1))
    read -r periodes bridees < <(awk '$1 == "nr_periods" { p = $2 } $1 == "nr_throttled" { b = $2 } END { print p + 0, b + 0 }' "${racine}/cpu.stat")
    plafonds=$(awk '$1 == "max" { print $2 }' "${racine}/memory.events" 2>/dev/null)
    # L'identifiant fait repartir les compteurs de zéro quand le conteneur est recréé
    hausse_de "${identifiant}_periodes" "$periodes"; ecoulees=$hausse
    hausse_de "${identifiant}_bridees" "$bridees"; gelees=$hausse
    hausse_de "${identifiant}_plafonds" "${plafonds:-0}"; atteintes=$hausse
    [[ -n "$premier_releve" ]] && continue
    (( atteintes >= 100 )) && signaler $WARNING "${nom} : limite de mémoire atteinte ${atteintes} fois en ${fenetre} min"
    (( ecoulees >= 300 )) || continue
    part=$((gelees * 100 / ecoulees))
    (( part > maximum )) && maximum=$part
    comparer "$part" "$seuil_warning" "$seuil_critical" "${nom} : processeur bridé ${part} % du temps"
done < <(jq -r '.[] | [(.Name | ltrimstr("/")), .Id[0:12], .State.Pid] | map(tostring) | join("\u001f")' <<< "$conteneurs")
wait $! || lecture_ratee
enregistrer
(( illisibles > 0 )) && signaler $UNKNOWN "${illisibles} conteneur(s) illisible(s) dans /sys/fs/cgroup"
mesure conteneurs "$total"
mesure bridage_maximal "$maximum" "%" "$seuil_warning" "$seuil_critical"
conclure "${total} conteneur(s), bridage maximal ${maximum} % en ${fenetre} min"
