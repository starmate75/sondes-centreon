#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_routes.sh
# Description : Vérifie la table de routage d'un serveur : route par défaut
#               unique, routes attendues présentes et passerelles qui répondent
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_routes.sh [-r <valeur>] [-D] [-A] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une route ajoutée à la main avec ip route add disparaît au redémarrage
# suivant, six mois plus tard. Deux cartes en DHCP donnent deux routes par
# défaut, et la moitié du trafic sort par la mauvaise.
#
# Contrôles :
#   - aucune route par défaut → CRITICAL ; plusieurs de même métrique → WARNING
#   - route exigée par -r absente, ou par une autre passerelle → CRITICAL
#   - passerelle qui ne répond pas à la résolution d'adresse (FAILED,
#     INCOMPLETE) → CRITICAL
#   - route vers une interface sans lien (linkdown, dead) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Route vers le réseau d'administration :
#   ./check_routes.sh -r 198.51.100.0/24=192.0.2.254
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_routes]=/usr/lib/nagios/plugins/check_routes.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

routes=""
sans_defaut=0
sans_arp=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -r  Routes exigées, séparées par des virgules : réseau, ou réseau=passerelle
  -D  Ne pas exiger de route par défaut
  -A  Ne pas vérifier que les passerelles répondent
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "r:DAt:h" opt; do
    case $opt in
        r) routes="$OPTARG" ;;
        D) sans_defaut=1 ;;
        A) sans_arp=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
command -v ip >/dev/null 2>&1 || { echo "UNKNOWN - ip introuvable"; exit $UNKNOWN; }

prefixe="Routage"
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

executer table4 ip -family inet route show table main
defauts=$(grep '^default' <<< "$table4"); nb_defaut=$(grep -c . <<< "$defauts"); total=$(grep -c . <<< "$table4")
if (( nb_defaut == 0 && sans_defaut == 0 )); then signaler $CRITICAL "aucune route par défaut"; fi
doublons=$(awk '{ m = 0; for (i = 1; i < NF; i++) if ($i == "metric") m = $(i + 1); print m }' <<< "$defauts" | sort | uniq -d | head -n 1)
[[ -n "$doublons" && "$nb_defaut" -gt 1 ]] && signaler $WARNING "plusieurs routes par défaut de même métrique : $(grep -oE 'via [^ ]+ dev [^ ]+' <<< "$defauts" | paste -sd';' | sed 's/;/, /g')"
for r in ${routes//,/ }; do
    reseau=${r%%=*}; voulue=""; [[ "$r" == *=* ]] && voulue=${r#*=}
    ligne=$(awk -v r="${reseau%/32}" '$1 == r' <<< "$table4")
    if [[ -z "$ligne" ]]; then signaler $CRITICAL "route vers ${reseau} absente"
    elif [[ -n "$voulue" && "$ligne" != *"via ${voulue} "* ]]; then signaler $CRITICAL "route vers ${reseau} par $(grep -oE 'via [^ ]+' <<< "$ligne" | cut -d' ' -f2 | head -n 1) au lieu de ${voulue}"; fi
done
mortes=$(grep -vE '^(default )?.*(docker|br-|virbr)' <<< "$table4" | grep -E ' (linkdown|dead)( |$)' | awk '{ print $1 }' | paste -sd',')
[[ -n "$mortes" ]] && signaler $WARNING "route(s) vers une interface sans lien : ${mortes}"
passerelles=$(grep -oE 'via [0-9.]+ dev [^ ]+' <<< "$table4" | awk '{ print $2, $4 }' | sort -u); nb=0
if (( sans_arp == 0 )); then
    while read -r p carte; do
        [[ -z "$p" ]] && continue
        nb=$((nb + 1)); [[ "$(cat "/sys/class/net/${carte}/type" 2>/dev/null)" == "1" ]] || continue
        # Une connexion vers le port 9 force la résolution, sans attendre de réponse
        timeout 1 bash -c "echo > /dev/udp/${p}/9" 2>/dev/null; sleep 0.2
        voisin=$(ip -4 neigh show "$p" dev "$carte" 2>/dev/null)
        [[ "$voisin" == *INCOMPLETE* ]] && { sleep 3; voisin=$(ip -4 neigh show "$p" dev "$carte" 2>/dev/null); }
        [[ -z "$voisin" || "$voisin" == *FAILED* || "$voisin" == *INCOMPLETE* ]] && signaler $CRITICAL "passerelle ${p} (${carte}) muette"
    done <<< "$passerelles"
fi
mesure routes "$total"
mesure routes_par_defaut "$nb_defaut"
conclure "${total} route(s), sortie par $(grep -oE 'via [^ ]+ dev [^ ]+' <<< "$defauts" | head -n 1 | sed 's/via //;s/ dev / sur /')$( (( nb > 0 )) && echo ", ${nb} passerelle(s) joignable(s)")"
