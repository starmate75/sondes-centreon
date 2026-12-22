#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_glusterfs.sh
# Description : Supervise une grappe GlusterFS : serveurs déconnectés, briques
#               arrêtées, fichiers à réparer et divergences (split-brain)
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_glusterfs.sh [-v <valeur>] [-w <n>] [-c <n>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Avec trois copies, la perte d'une brique ne se voit pas depuis les clients.
# Les fichiers écrits entre-temps attendent leur réparation, et si une seconde
# brique tombe avant, ils divergent.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - serveur déconnecté, brique arrêtée, volume arrêté → CRITICAL
#   - fichiers à réparer ≥ -w / -c (défaut 1 / 1000)
#   - fichier en divergence → CRITICAL : à trancher à la main
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Un volume très sollicité :
#   ./check_glusterfs.sh -v images -w 50
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_glusterfs]=/usr/bin/sudo /usr/lib/nagios/plugins/check_glusterfs.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

volumes=""
seuil_warning=1
seuil_critical=1000
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -v  Volumes à surveiller, séparés par des virgules (défaut : tous)
  -w  Fichiers à réparer avant WARNING (défaut 1)
  -c  Fichiers à réparer avant CRITICAL (défaut 1000)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "v:w:c:t:h" opt; do
    case $opt in
        v) volumes="$OPTARG" ;;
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
for outil in gluster xmllint timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="GlusterFS"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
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
pgrep -x glusterd >/dev/null || { signaler $CRITICAL "service glusterd arrêté"; conclure ""; }
executer pairs gluster --mode=script --xml peer status
xmllint --noout - <<< "$pairs" 2>/dev/null || { echo "UNKNOWN - ${prefixe} : réponse illisible"; exit $UNKNOWN; }
lire_xml() { xmllint --xpath "$2" - <<< "$1" 2>/dev/null; }
serveurs=$(lire_xml "$pairs" 'count(//peer)')
while read -r nom; do [[ -n "$nom" ]] && signaler $CRITICAL "serveur ${nom} déconnecté"; done < <(lire_xml "$pairs" '//peer[connected="0"]/hostname/text()' | tr -s '\n')
executer detail gluster --mode=script --xml volume info
total=0; reparer=0; divergents=0
while read -r nom; do
    [[ -z "$nom" ]] && continue
    [[ -n "$volumes" && ",${volumes}," != *",${nom},"* ]] && continue
    total=$((total + 1)); chemin="//volume[name=\"${nom}\"]"
    [[ "$(lire_xml "$detail" "string(${chemin}/statusStr)")" == "Started" ]] || { signaler $CRITICAL "volume ${nom} arrêté"; continue; }
    executer situation gluster --mode=script --xml volume status "$nom"
    while read -r brique; do [[ -n "$brique" ]] && signaler $CRITICAL "volume ${nom} : brique ${brique} arrêtée"; done < <(lire_xml "$situation" '//node[status="0" and starts-with(path, "/")]' | tr -d '\n' | sed 's#</node>#\n#g' | sed -nE 's#.*<hostname>([^<]*)</hostname>.*<path>([^<]*)</path>.*#\1:\2#p')
    [[ "$(lire_xml "$detail" "string(${chemin}/replicaCount)")" -gt 1 || "$(lire_xml "$detail" "string(${chemin}/disperseCount)")" -gt 0 ]] || continue
    executer soin gluster --mode=script volume heal "$nom" info summary
    # Chaque brique valide compte les mêmes fichiers : c'est la plus chargée qui fait foi
    n=$(awk -F': *' '/^Total Number of entries/ { if ($2 > s) s = $2 } END { print s + 0 }' <<< "$soin"); d=$(awk -F': *' '/split-brain/ { if ($2 > s) s = $2 } END { print s + 0 }' <<< "$soin")
    reparer=$((reparer + n)); divergents=$((divergents + d))
    comparer "$n" "$seuil_warning" "$seuil_critical" "volume ${nom} : ${n} fichier(s) à réparer"
    (( d > 0 )) && signaler $CRITICAL "volume ${nom} : ${d} fichier(s) en divergence"
done < <(lire_xml "$detail" '//volume/name/text()' | tr -s '\n')
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun volume${volumes:+ parmi ${volumes}}"; exit $UNKNOWN; }
mesure serveurs "$((serveurs + 1))"
mesure volumes "$total"
mesure fichiers_a_reparer "$reparer" "" "$seuil_warning" "$seuil_critical"
mesure fichiers_divergents "$divergents" "" "" 1
conclure "$((serveurs + 1)) serveur(s), ${total} volume(s) démarrés, aucun fichier à réparer"
