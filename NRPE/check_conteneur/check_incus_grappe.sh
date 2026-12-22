#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_incus_grappe.sh
# Description : Surveille une grappe Incus ou LXD : membres hors ligne ou
#               évacués, et marge avant la perte du quorum de sa base répartie
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_incus_grappe.sh [-E <valeur>] [-o <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un membre évacué pour maintenance puis oublié ne reçoit plus aucune instance,
# et la grappe a perdu une machine de secours. La base de la grappe tient sur
# trois votants : au deuxième perdu, plus aucune commande ne passe.
#
# Droits : groupe incus-admin (lxd pour LXD), ou exécution par sudo.
#
# Contrôles :
#   - membre hors ligne → CRITICAL ; évacué ou bloqué → WARNING
#   - votants de la base en ligne : un de plus que la majorité ou moins →
#     CRITICAL dès qu'il en manque un
#   - base injoignable → CRITICAL
#   - machine hors de toute grappe → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Outil LXD :
#   ./check_incus_grappe.sh -o lxc
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_incus_grappe]=/usr/lib/nagios/plugins/check_incus_grappe.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

exclusion=""
client=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -E  Expression régulière des membres à ignorer
  -o  Commande à utiliser : incus ou lxc (défaut : la première trouvée)
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

while getopts "E:o:t:h" opt; do
    case $opt in
        E) exclusion="$OPTARG" ;;
        o) client="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Grappe Incus"
etat=$OK
problemes=()
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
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

if [[ -z "$client" ]]; then command -v incus >/dev/null 2>&1 && client=incus || client=lxc; fi
command -v "$client" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : ni incus ni lxc sur cette machine"; exit $UNKNOWN; }
donnees=$(timeout "$delai" "$client" cluster list --format json 2>&1)
if ! jq -e 'type == "array"' <<< "$donnees" >/dev/null 2>&1; then
    donnees=$(tail -1 <<< "$donnees" | tr '|' '/' | cut -c1-140)
    grep -qi "isn't part of a cluster\|not part of a cluster\|not clustered" <<< "$donnees" && { echo "UNKNOWN - ${prefixe} : cette machine n'appartient à aucune grappe"; exit $UNKNOWN; }
    grep -qiE 'permission|forbidden|not authorized' <<< "$donnees" && { echo "UNKNOWN - ${prefixe} : $(id -un) n'a pas accès au démon (${donnees})"; exit $UNKNOWN; }
    echo "CRITICAL - ${prefixe} : grappe injoignable (${donnees:-délai de ${delai} s dépassé})"; exit $CRITICAL
fi
total=0; en_ligne=0; votants=0; votants_en_ligne=0
while IFS="$SEP" read -r nom statut texte votant; do
    [[ -z "$nom" ]] && continue
    if [[ "$votant" == "true" ]]; then
        votants=$((votants + 1)); [[ "$statut" == "Offline" ]] || votants_en_ligne=$((votants_en_ligne + 1))
    fi
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    case $statut in
        Online) en_ligne=$((en_ligne + 1)) ;;
        Offline) signaler $CRITICAL "membre ${nom} hors ligne (${texte})" ;;
        *) signaler $WARNING "membre ${nom} : ${statut} (${texte})" ;;
    esac
done < <(jq -r '.[] | [.server_name, .status, ((.message // "") | gsub("\n"; " ") | .[0:100]), (((.roles // []) | any(. == "database" or . == "database-leader" or . == "database-voter")) | tostring)] | join("\u001f")' <<< "$donnees")
wait $! || lecture_ratee
marge=$((votants_en_ligne - (votants / 2 + 1)))
(( votants_en_ligne < votants && marge <= 0 )) && signaler $CRITICAL "${votants_en_ligne} votant(s) en ligne sur ${votants} : la prochaine perte bloque la grappe"
mesure membres "$total"
mesure membres_en_ligne "$en_ligne"
mesure marge_quorum "$marge"
conclure "${en_ligne} membre(s) en ligne sur ${total}, ${votants} votant(s), $( (( marge > 0 )) && echo "${marge} perte(s) tolérée(s)" || echo "aucune perte tolérée")"
