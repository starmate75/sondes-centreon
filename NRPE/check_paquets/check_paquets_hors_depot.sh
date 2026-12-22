#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_paquets_hors_depot.sh
# Description : Recense les paquets installés qu'aucun dépôt ne fournit plus,
#               et qui ne recevront donc aucune correction de sécurité
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_paquets_hors_depot.sh [-w <n>] [-c <n>] [-E <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un .deb téléchargé à la main il y a trois ans, une bibliothèque restée d'une
# version précédente de la distribution : « 0 mise à jour en attente », et
# pourtant des failles connues. Lecture du cache local des dépôts, sans accès
# au réseau.
#
# Contrôles :
#   - paquets installés absents de tous les dépôts ≥ -w / -c (défaut 1 / aucun)
#   - liste des dépôts vide ou jamais téléchargée → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Agents installés volontairement à la main :
#   ./check_paquets_hors_depot.sh -E '^(agent-exemple|linux-image)'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_paquets_hors_depot]=/usr/lib/nagios/plugins/check_paquets_hors_depot.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=1
seuil_critical=""
exclusion="^(linux-(image|headers|modules)|kernel|gpg-pubkey)"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Paquets avant WARNING (défaut 1)
  -c  Paquets avant CRITICAL (facultatif)
  -E  Expression régulière des paquets à ignorer (défaut : anciens noyaux)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "w:c:E:t:h" opt; do
    case $opt in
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
for nombre in seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v timeout >/dev/null 2>&1 || { echo "UNKNOWN - timeout introuvable"; exit $UNKNOWN; }

prefixe="Paquets hors dépôt"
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

if command -v apt-cache >/dev/null 2>&1; then
    executer connus apt-cache dumpavail
    (( $(grep -c '^Package:' <<< "$connus") > 100 )) || { echo "UNKNOWN - ${prefixe} : liste des dépôts vide (apt update)"; exit $UNKNOWN; }
    # apt-cache policy : une seule source, /var/lib/dpkg/status, veut dire « installé, fourni par personne »
    executer orphelins bash -c "dpkg-query -W -f '\${db:Status-Abbrev} \${binary:Package}\n' | awk '\$1 ~ /^.i/ { print \$2 }' | xargs apt-cache policy | awk '/^[^ ]/ { p = \$1; sub(/:\$/, \"\", p) } /^ +(\\*\\*\\* )?.*[0-9]/ && !/^ +(Installed|Candidate|Installé|Candidat)/ { if (\$0 ~ /^ +[0-9]+ [a-z]+:|^ +-?[0-9]+ (http|https|file|cdrom|mirror)/) ok[p] = 1; vu[p] = 1 } END { for (p in vu) if (!(p in ok)) print p }' | sort"
    total=$(dpkg-query -W -f '${db:Status-Abbrev}\n' | grep -c '^.i')
elif command -v dnf >/dev/null 2>&1; then
    executer connus dnf -q -C repoquery --available --qf '%{name}\n'
    (( $(grep -c . <<< "$connus") > 100 )) || { echo "UNKNOWN - ${prefixe} : cache des dépôts vide pour $(id -un) (dnf makecache)"; exit $UNKNOWN; }
    # Comparaison par nom : une version ancienne encore suivie par un dépôt n'est pas orpheline
    orphelins=$(comm -23 <(rpm -qa --qf '%{NAME}\n' | sort -u) <(grep . <<< "$connus" | sort -u))
    total=$(rpm -qa | wc -l)
else
    echo "UNKNOWN - ${prefixe} : ni apt ni dnf sur cette machine"; exit $UNKNOWN
fi
[[ -n "$exclusion" ]] && orphelins=$(grep -vE -- "$exclusion" <<< "$orphelins")
nombre=$(grep -c . <<< "$orphelins")
liste=$(head -8 <<< "$orphelins" | paste -sd, | sed 's/,/, /g'); (( nombre > 8 )) && liste+=" et $((nombre - 8)) autre(s)"
comparer "$nombre" "$seuil_warning" "$seuil_critical" "${nombre} paquet(s) fournis par aucun dépôt : ${liste}"
mesure paquets "$total"
mesure paquets_hors_depot "$nombre" "" "$seuil_warning" "$seuil_critical"
conclure "${total} paquets installés, tous suivis par un dépôt"
