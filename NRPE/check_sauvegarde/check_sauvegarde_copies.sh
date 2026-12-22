#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sauvegarde_copies.sh
# Description : Applique la règle 3-2-1 : le même jeu de sauvegardes doit
#               exister à plusieurs endroits, sur des disques différents, et y
#               être à jour
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_sauvegarde_copies.sh [-d <valeur>] [-n <n>] [-c <n>]
#               [-e <n>] [-D] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Deux copies sur le même disque n'en font qu'une. La sonde vérifie que les
# emplacements reposent sur des systèmes de fichiers distincts, que chacun a
# reçu la dernière sauvegarde, et que les tailles concordent. Côté distant, une
# clé SSH et la commande find suffisent.
#
# Droits : root, donc sudo dans la commande NRPE ; ou un compte qui lit toutes
# les copies
#
# Contrôles :
#   - moins de -n emplacements à jour (défaut 2) → CRITICAL
#   - emplacement en retard ou injoignable → WARNING
#   - deux copies locales sur le même système de fichiers → WARNING, sauf avec
#     -D
#   - tailles de la dernière copie différentes de plus de -e % (défaut 20) →
#     WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Disque local, NAS et serveur distant :
#   ./check_sauvegarde_copies.sh -d /srv/sauvegardes,/mnt/nas/sauvegardes,sonde@srv-exemple:/copies -n 3
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_sauvegarde_copies]=/usr/bin/sudo /usr/lib/nagios/plugins/check_sauvegarde_copies.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

emplacements=""
minimum=2
seuil_critical=50
ecart=20
meme_disque=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Emplacements des copies, séparés par des virgules : répertoires, motifs,
      ou compte@machine:répertoire (obligatoire)
  -n  Copies à jour exigées (défaut 2)
  -c  Âge maximum de la copie la plus récente d'un emplacement, en heures
      (défaut 50)
  -e  Écart de taille toléré entre les dernières copies, en % (défaut 20)
  -D  Accepter deux copies sur le même système de fichiers
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "d:n:c:e:Dt:h" opt; do
    case $opt in
        d) emplacements="$OPTARG" ;;
        n) minimum="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        e) ecart="$OPTARG" ;;
        D) meme_disque=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in minimum seuil_critical ecart delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Copies de sauvegarde"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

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

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
}

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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

exiger_root
[[ -n "$emplacements" ]] || { echo "UNKNOWN - ${prefixe} : préciser les emplacements avec -d"; exit $UNKNOWN; }
total=0; valables=0; disques=" "; mini=0; maxi=0; maintenant=$(date +%s); retard_max=0
while IFS= read -r e; do
    [[ -z "$e" ]] && continue
    total=$((total + 1))
    # Le plus récent des fichiers : « date taille nom »
    if [[ "$e" =~ ^[^/]+: ]]; then
        chemin=${e#*:}
        ligne=$(timeout "$delai" ssh -o BatchMode=yes -o ConnectTimeout=8 "${e%%:*}" "find '${chemin//\'/}' -maxdepth 2 -type f -printf '%T@ %s %f\n' 2>/dev/null | sort -rn | head -n 1" 2>/dev/null </dev/null); (( $? == 0 )) || { signaler $WARNING "${e} injoignable"; continue; }
        disque="distant:${e%%:*}"
    else
        [[ -d "$e" ]] || compgen -G "$e" >/dev/null || { signaler $WARNING "${e} absent"; continue; }
        # shellcheck disable=SC2086
        ligne=$(find $e -maxdepth 2 -type f -printf '%T@ %s %f\n' 2>/dev/null | sort -rn | head -n 1)
        disque=$(stat -c %d "$(compgen -G "$e" | head -n 1)" 2>/dev/null)
    fi
    [[ -n "$ligne" ]] || { signaler $WARNING "${e} : aucune sauvegarde"; continue; }
    read -r quand taille _ <<< "$ligne"; age_h=$(( (maintenant - ${quand%.*}) / 3600 )); (( age_h > retard_max )) && retard_max=$age_h
    if LC_ALL=C awk -v a="$age_h" -v b="$seuil_critical" 'BEGIN { exit !(a >= b) }'; then signaler $WARNING "${e} : dernière copie il y a $(duree $((age_h * 3600)))"; continue; fi
    if [[ "$disques" == *" ${disque} "* && "$meme_disque" == "0" ]]; then signaler $WARNING "${e} est sur le même $([[ "$disque" == distant* ]] && echo serveur || echo disque) qu'une autre copie"; continue; fi
    disques+="${disque} "; valables=$((valables + 1))
    (( mini == 0 || taille < mini )) && mini=$taille; (( taille > maxi )) && maxi=$taille
done < <(tr ',' '\n' <<< "$emplacements")
LC_ALL=C awk -v a="$valables" -v b="$minimum" 'BEGIN { exit !(a < b) }' && signaler $CRITICAL "${valables} copie(s) valable(s) pour ${minimum} exigée(s)"
difference=$(( maxi > 0 ? (maxi - mini) * 100 / maxi : 0 ))
LC_ALL=C awk -v a="$difference" -v b="$ecart" 'BEGIN { exit !(a > b) }' && signaler $WARNING "les dernières copies diffèrent de ${difference} % ($(octets "$mini") et $(octets "$maxi"))"
mesure copies_valables "$valables" "" "" "${minimum}:"
mesure emplacements "$total"
mesure age_maximal "$retard_max" "h" "" "$seuil_critical"
conclure "${valables} copie(s) à jour sur des supports distincts, la plus ancienne de ${retard_max} h"
