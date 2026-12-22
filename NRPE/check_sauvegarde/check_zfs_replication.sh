#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_zfs_replication.sh
# Description : Compare les instantanés d'un volume ZFS à ceux de sa copie
#               (syncoid, zrepl, zfs send) et mesure le retard réel de la
#               réplication
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_zfs_replication.sh [-s <valeur>] [-d <valeur>] [-w <n>]
#               [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Sans instantané commun aux deux côtés, plus aucun envoi incrémental n'est
# possible : il faut tout recopier. Cela arrive quand le nettoyage de la source
# passe plus vite que la réplication en panne. La comparaison se fait par
# identifiant (guid), un nom identique ne prouvant rien.
#
# Côté distant, seule la commande zfs list est utilisée ; une clé SSH suffit.
#
# Contrôles :
#   - plus aucun instantané commun → CRITICAL : recopie complète à prévoir
#   - retard entre le dernier instantané de la source et le dernier copié ≥ -w
#     / -c heures (défaut 26 / 50)
#   - dernier instantané commun plus vieux que -c heures → CRITICAL, même si la
#     source n'en prend plus
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Copie sur un second serveur :
#   ./check_zfs_replication.sh -s reserve/donnees -d sonde@srv-exemple:secours/donnees -w 3 -c 12
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_zfs_replication]=/usr/lib/nagios/plugins/check_zfs_replication.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

source=""
copie=""
seuil_warning=26
seuil_critical=50
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -s  Volume d'origine, précédé de compte@machine: s'il est distant
      (obligatoire)
  -d  Volume répliqué, même écriture (obligatoire)
  -w  Retard avant WARNING, en heures (défaut 26)
  -c  Retard avant CRITICAL, en heures (défaut 50)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "s:d:w:c:t:h" opt; do
    case $opt in
        s) source="$OPTARG" ;;
        d) copie="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in zfs timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Réplication ZFS"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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

[[ -n "$source" && -n "$copie" ]] || { echo "UNKNOWN - ${prefixe} : préciser les deux volumes avec -s et -d"; exit $UNKNOWN; }
lister() {
    local v=$2
    if [[ "$v" == *:* ]]; then executer "$1" ssh -o BatchMode=yes -o ConnectTimeout=8 "${v%%:*}" "zfs list -Hp -d 1 -t snapshot -o guid,creation,name -s creation '${v#*:}'"
    else executer "$1" zfs list -Hp -d 1 -t snapshot -o guid,creation,name -s creation "$v"; fi
}
lister origine "$source"; lister distant "$copie"
[[ -n "$origine" ]] || { signaler $CRITICAL "aucun instantané sur ${source}"; conclure ""; }
[[ -n "$distant" ]] || { signaler $CRITICAL "aucun instantané sur ${copie}"; conclure ""; }
commun=$(awk -F'\t' 'NR == FNR { g[$1] = 1; next } $1 in g { d = $0 } END { print d }' <(printf '%s\n' "$distant") <(printf '%s\n' "$origine"))
[[ -n "$commun" ]] || { signaler $CRITICAL "plus aucun instantané commun : recopie complète nécessaire"; conclure ""; }
IFS=$'\t' read -r _ date_commune nom_commun <<< "$commun"; IFS=$'\t' read -r _ date_source _ <<< "$(tail -n 1 <<< "$origine")"
retard=$(( (date_source - date_commune) / 3600 )); age_h=$(( ($(date +%s) - date_commune) / 3600 ))
attente=$(awk -F'\t' -v d="$date_commune" '$2 > d' <<< "$origine" | grep -c .)
comparer "$retard" "$seuil_warning" "$seuil_critical" "copie en retard de $(duree $((retard * 3600))), ${attente} instantané(s) à envoyer"
(( retard < ${seuil_warning%.*} )) && comparer "$age_h" "" "$seuil_critical" "dernier instantané copié il y a $(duree $((age_h * 3600))), la source n'en prend plus"
mesure retard "$retard" "h" "$seuil_warning" "$seuil_critical"
mesure instantanes_en_attente "$attente"
mesure age_dernier_commun "$age_h" "h" "" "$seuil_critical"
conclure "copie à jour, ${attente} instantané(s) en attente, dernier commun ${nom_commun#*@} (${age_h} h)"
