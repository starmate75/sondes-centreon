#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_snap.sh
# Description : Surveille les paquets Snap : mises à jour en attente ou
#               bloquées, dernier rafraîchissement, services arrêtés et place
#               prise par les anciennes versions
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_snap.sh [-j <n>] [-w <n>] [-B] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Snap se met à jour seul, sauf quand l'application reste ouverte, quand
# quelqu'un a lancé snap refresh --hold, ou quand le démon n'atteint plus le
# magasin. Chaque version précédente reste sur le disque.
#
# Contrôles :
#   - dernier rafraîchissement plus vieux que -j jours (défaut 7) → CRITICAL
#   - mises à jour en attente ≥ -w (défaut 1), suspension en place → WARNING
#   - service d'un paquet activé mais arrêté → CRITICAL
#   - anciennes versions : place occupée donnée dans la sortie
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur dont les mises à jour sont suspendues volontairement :
#   ./check_snap.sh -B -w 10 -j 60
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_snap]=/usr/lib/nagios/plugins/check_snap.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

jours=7
seuil_warning=1
bloques_ok=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -j  Âge maximum du dernier rafraîchissement, en jours (défaut 7)
  -w  Mises à jour en attente avant WARNING (défaut 1)
  -B  Accepter les paquets dont la mise à jour est suspendue
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "j:w:Bt:h" opt; do
    case $opt in
        j) jours="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        B) bloques_ok=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in jours seuil_warning delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in snap timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Snap"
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

export LC_ALL=C.UTF-8
systemctl is-active --quiet snapd.socket || { signaler $CRITICAL "démon snapd arrêté"; conclure ""; }
executer liste snap list --all
total=$(awk 'NR > 1 && !/disabled/' <<< "$liste" | grep -c .)
(( total == 0 )) && conclure "aucun paquet Snap installé"
executer rythme snap refresh --time
dernier=$(sed -nE 's/^last: *//p' <<< "$rythme"); age_j=0
if [[ -n "$dernier" && "$dernier" != "n/a" ]]; then
    instant=$(date -d "$(sed -E 's/^yesterday at ([^,]*).*/yesterday \1/; s/^today at ([^,]*).*/today \1/; s/^([0-9]+) days ago, at ([^ ]*).*/\1 days ago \2/' <<< "$dernier")" +%s 2>/dev/null)
    [[ -n "$instant" ]] && age_j=$(( ($(date +%s) - instant) / 86400 ))
    comparer "$age_j" "" "$jours" "dernier rafraîchissement il y a ${age_j} j"
fi
executer attente snap refresh --list
nombre=$(awk 'NR > 1' <<< "$attente" | grep -c .)
comparer "$nombre" "$seuil_warning" "" "${nombre} mise(s) à jour en attente : $(awk 'NR > 1 { print $1 }' <<< "$attente" | head -5 | paste -sd, | sed 's/,/, /g')"
if (( bloques_ok == 0 )); then
    # snapd se suspend lui-même quelques heures après l'installation : seule une suspension durable compte
    grep '^hold:' <<< "$rythme" | grep -qvE 'today|tomorrow' && signaler $WARNING "mises à jour suspendues ($(sed -nE 's/^hold: *//p' <<< "$rythme"))"
    figes=$(awk '/held/ && !/disabled/ { print $1 }' <<< "$liste" | paste -sd, | sed 's/,/, /g')
    [[ -n "$figes" ]] && signaler $WARNING "mise à jour suspendue pour ${figes}"
fi
arretes=$(timeout "$delai" snap services 2>/dev/null | awk 'NR > 1 && $2 == "enabled" && $3 == "inactive" && $4 !~ /activated|timer/ { print $1 }' | paste -sd, | sed 's/,/, /g')
[[ -n "$arretes" ]] && signaler $CRITICAL "service(s) arrêté(s) : ${arretes}"
anciennes=0; place=0
while read -r nom revision; do
    [[ -z "$nom" ]] && continue
    anciennes=$((anciennes + 1)); t=$(stat -c %s "/var/lib/snapd/snaps/${nom}_${revision}.snap" 2>/dev/null); place=$((place + ${t:-0}))
done < <(awk '/disabled/ { print $1, $3 }' <<< "$liste")
mesure paquets "$total"
mesure mises_a_jour "$nombre" "" "$seuil_warning"
mesure age_rafraichissement "$age_j" "j" "" "$jours"
mesure anciennes_versions "$anciennes"
mesure place_anciennes_versions "$((place / 1048576))" "Mo"
conclure "${total} paquet(s) à jour, rafraîchis il y a ${age_j} j, ${anciennes} ancienne(s) version(s) ($(octets "$place"))"
