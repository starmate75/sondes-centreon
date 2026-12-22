#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_zfs_instantanes.sh
# Description : Vérifie que chaque volume ZFS a un instantané récent (sanoid,
#               zfs-auto-snapshot, TrueNAS…) et que les anciens sont bien
#               effacés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_zfs_instantanes.sh [-d <valeur>] [-w <n>] [-c <n>]
#               [-n <n>] [-r <n>] [-m <valeur>] [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un nouveau volume créé en dehors de l'arborescence surveillée par sanoid n'a
# aucun instantané, et rien ne le dit. La sonde part des volumes réels, pas de
# la configuration : ce qui n'est pas protégé apparaît.
#
# Contrôles :
#   - dernier instantané plus vieux que -w / -c heures (défaut 26 / 50), ou
#     aucun → CRITICAL
#   - instantanés ≥ -n par volume (défaut 500) → WARNING : le nettoyage ne
#     passe plus
#   - espace retenu ≥ -r Go (facultatif) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Volume de sauvegarde, sans ses zones de travail :
#   ./check_zfs_instantanes.sh -d reserve/donnees -E '/(tmp|cache)$'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_zfs_instantanes]=/usr/lib/nagios/plugins/check_zfs_instantanes.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

volumes=""
seuil_warning=26
seuil_critical=50
plafond=500
retenu=""
motif=""
exclusion=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Volumes à surveiller, séparés par des virgules, sous-volumes compris
      (défaut : tous)
  -w  Âge du dernier instantané avant WARNING, en heures (défaut 26)
  -c  Âge du dernier instantané avant CRITICAL, en heures (défaut 50)
  -n  Instantanés par volume avant WARNING (défaut 500)
  -r  Espace retenu par les instantanés d'un volume avant WARNING, en Go
      (facultatif)
  -m  Ne compter que les instantanés dont le nom correspond à cette expression
      régulière
  -E  Expression régulière des volumes à ignorer
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "d:w:c:n:r:m:E:t:h" opt; do
    case $opt in
        d) volumes="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        n) plafond="$OPTARG" ;;
        r) retenu="$OPTARG" ;;
        m) motif="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical plafond retenu delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in zfs timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Instantanés ZFS"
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

cibles=(); [[ -n "$volumes" ]] && mapfile -t cibles < <(tr ',' '\n' <<< "$volumes")
executer liste zfs list -Hp -r -t filesystem,volume -o name,usedbysnapshots "${cibles[@]}"
executer releve zfs list -Hp -r -t snapshot -o name,creation "${cibles[@]}"
[[ -n "$liste" ]] || { echo "UNKNOWN - ${prefixe} : aucun volume ZFS"; exit $UNKNOWN; }
total=0; doyen=0; nombre_max=0; espace=0
while IFS="$SEP" read -r nom pris n derniere; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    # Le volume racine d'un pool ne sert le plus souvent que de conteneur
    [[ "$nom" != */* && -z "$volumes" ]] && grep -q "^${nom}/" <<< "$liste" && (( n == 0 )) && continue
    total=$((total + 1)); (( n > nombre_max )) && nombre_max=$n; espace=$((espace + pris))
    if (( n == 0 )); then signaler $CRITICAL "${nom} : aucun instantané"; continue; fi
    age_h=$(( ($(date +%s) - derniere) / 3600 )); (( age_h > doyen )) && doyen=$age_h
    comparer "$age_h" "$seuil_warning" "$seuil_critical" "${nom} : dernier instantané il y a $(duree $((age_h * 3600)))"
    comparer "$n" "$plafond" "" "${nom} : ${n} instantanés"
    comparer "$((pris / 1073741824))" "$retenu" "" "${nom} : $(octets "$pris") retenus par les instantanés"
done < <(MOTIF="$motif" awk -F'\t' -v s="$SEP" 'NR == FNR { split($1, a, "@"); if (ENVIRON["MOTIF"] == "" || a[2] ~ ENVIRON["MOTIF"]) { n[a[1]]++; if ($2 > d[a[1]]) d[a[1]] = $2 } next } $1 != "" { print $1 s $2 s n[$1] + 0 s d[$1] + 0 }' <(printf '%s\n' "$releve") <(printf '%s\n' "$liste"))
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun volume à surveiller"; exit $UNKNOWN; }
mesure volumes "$total"
mesure age_maximal "$doyen" "h" "$seuil_warning" "$seuil_critical"
mesure instantanes_maximum "$nombre_max" "" "$plafond"
mesure espace_retenu "$((espace / 1073741824))" "Go"
conclure "${total} volume(s), instantané le plus ancien de ${doyen} h, $(octets "$espace") retenus"
