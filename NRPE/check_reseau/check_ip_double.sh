#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ip_double.sh
# Description : Cherche une autre machine qui répondrait à l'une des adresses
#               IPv4 de ce serveur
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_ip_double.sh [-i <valeur>] [-E <valeur>] [-v <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un serveur restauré à côté de l'original, une imprimante réglée à la main :
# deux machines, une adresse. Les connexions tombent sur l'une ou l'autre selon
# le cache du commutateur, et la panne disparaît quand on la cherche.
#
# La sonde pose la question ARP que toute machine devrait poser au démarrage
# (RFC 5227) ; elle n'annonce rien et ne perturbe pas l'autre machine.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - réponse d'une autre adresse MAC pour une adresse de ce serveur →
#     CRITICAL, avec cette MAC
#   - interface sans lien → ignorée ; aucune adresse à contrôler → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Nœud portant une adresse flottante :
#   ./check_ip_double.sh -v 192.0.2.100
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_ip_double]=/usr/bin/sudo /usr/lib/nagios/plugins/check_ip_double.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

interfaces=""
exclusion="^(lo|docker|br-[0-9a-f]{12}|virbr|veth|tap|vnet|tun|wg|cni|flannel|cali)"
virtuelles=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -i  Interfaces à contrôler, séparées par des virgules (défaut : toutes celles
      qui ont une adresse)
  -E  Interfaces à ignorer, expression régulière (défaut : boucle locale,
      conteneurs, tunnels)
  -v  Adresses partagées normalement (VRRP, haute disponibilité), séparées par
      des virgules
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "i:E:v:t:h" opt; do
    case $opt in
        i) interfaces="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        v) virtuelles="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in ip arping; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Adresse en double"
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
executer adresses ip -4 -o addr show up scope global
total=0; codes_admis="0|1|2"
while read -r _ interface _ adresse _; do
    [[ -z "$interface" ]] && continue
    [[ -n "$interfaces" && ",${interfaces}," != *",${interface},"* ]] && continue
    [[ -z "$interfaces" && -n "$exclusion" && "$interface" =~ $exclusion ]] && continue
    adresse=${adresse%%/*}; [[ ",${virtuelles}," == *",${adresse},"* ]] && continue
    [[ "$(cat "/sys/class/net/${interface}/carrier" 2>/dev/null)" == "1" ]] || continue
    [[ "$(cat "/sys/class/net/${interface}/type" 2>/dev/null)" == "1" ]] || continue
    total=$((total + 1)); siennes=" $(cat /sys/class/net/*/address 2>/dev/null | tr 'a-f\n' 'A-F ') "
    # Deux programmes portent ce nom : celui d'iputils (-D) et celui de Thomas Habets (-d)
    if arping -h 2>&1 | grep -q -- '-D'; then executer reponse arping -D -c 2 -w 3 -I "$interface" "$adresse"; else executer reponse arping -c 2 -w 3 -S 0.0.0.0 -i "$interface" "$adresse"; fi
    autres=$(grep -iE 'reply|bytes from' <<< "$reponse" | grep -oiE '([0-9a-f]{2}:){5}[0-9a-f]{2}' | tr 'a-f' 'A-F' | sort -u | while read -r m; do [[ "$siennes" == *" ${m} "* ]] || echo "$m"; done | paste -sd',')
    [[ -n "$autres" ]] && signaler $CRITICAL "${adresse} (${interface}) aussi utilisée par ${autres}"
done <<< "$adresses"
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucune adresse IPv4 à contrôler"; exit $UNKNOWN; }
mesure adresses "$total"
mesure adresses_en_double "${#problemes[@]}" "" "" 1
conclure "${total} adresse(s), aucune utilisée ailleurs"
