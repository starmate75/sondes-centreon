#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ipv6.sh
# Description : Contrôle la connexion IPv6 d'un serveur : adresse publique,
#               route par défaut, annonces de routeur et connectivité réelle
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_ipv6.sh [-i <valeur>] [-d <valeur>] [-e <n>] [-T]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'IPv6 cassé ne se voit pas, il ralentit : chaque connexion essaie d'abord
# l'adresse IPv6, attend, puis se rabat. La route par défaut vient d'annonces
# du routeur, valables trente minutes ; un pare-feu qui bloque ICMPv6, et elle
# s'efface sans bruit.
#
# Contrôles :
#   - aucune adresse globale → CRITICAL ; adresse en double (dadfailed) →
#     CRITICAL
#   - aucune route par défaut → CRITICAL ; expirant sous -e secondes (défaut
#     300) → WARNING : le routeur n'annonce plus
#   - passerelle ou destination injoignable → CRITICAL
#   - IPv6 désactivé → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Deux destinations extérieures :
#   ./check_ipv6.sh -d 2001:db8::1,2001:db8::2
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_ipv6]=/usr/lib/nagios/plugins/check_ipv6.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

interface=""
destinations=""
expiration=300
sans_doublon=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -i  Interface à contrôler (défaut : toutes)
  -d  Adresses IPv6 à joindre, séparées par des virgules (défaut : la
      passerelle)
  -e  Durée de vie restante de la route par défaut avant WARNING, en secondes
      (défaut 300)
  -T  Ne pas signaler les adresses en double
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "i:d:e:Tt:h" opt; do
    case $opt in
        i) interface="$OPTARG" ;;
        d) destinations="$OPTARG" ;;
        e) expiration="$OPTARG" ;;
        T) sans_doublon=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in expiration delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in ip ping; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="IPv6"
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

[[ -r /proc/net/if_inet6 ]] || { echo "UNKNOWN - ${prefixe} : IPv6 désactivé dans le noyau"; exit $UNKNOWN; }
portee=(); [[ -n "$interface" ]] && { [[ -e "/sys/class/net/${interface}" ]] || { echo "UNKNOWN - ${prefixe} : interface ${interface} absente"; exit $UNKNOWN; }; portee=(dev "$interface"); }
executer adresses ip -6 -o addr show scope global "${portee[@]}"
globales=$(grep -vE ' (fc|fd)[0-9a-f]{2}:| deprecated ' <<< "$adresses" | grep -c .); locales=$(grep -cE ' (fc|fd)[0-9a-f]{2}:' <<< "$adresses")
(( globales == 0 )) && signaler $CRITICAL "aucune adresse IPv6 publique$( (( locales > 0 )) && echo ", seulement ${locales} adresse(s) privée(s)")"
double=$(grep dadfailed <<< "$adresses" | awk '{ print $4 " sur " $2 }' | paste -sd',')
[[ -n "$double" ]] && (( sans_doublon == 0 )) && signaler $CRITICAL "adresse en double : ${double}"
executer defaut ip -6 -o route show default "${portee[@]}"
passerelle=""
if [[ -z "$defaut" ]]; then signaler $CRITICAL "aucune route IPv6 par défaut"
else
    # « ip route show … dev X » n'écrit pas l'interface dans sa réponse
    read -r passerelle carte < <(awk -v i="$interface" '{ v = ""; for (n = 1; n < NF; n++) { if ($n == "via") v = $(n + 1); if ($n == "dev") i = $(n + 1) } if (v != "") { print v, i; exit } }' <<< "$defaut")
    [[ "$passerelle" == fe80:* ]] && passerelle+="%${carte}"
    reste=$(grep -oE 'expires -?[0-9]+' <<< "$defaut" | awk '{ print $2 }' | sort -n | tail -n 1)
    [[ -n "$reste" ]] && (( reste < ${expiration%.*} )) && signaler $WARNING "route par défaut expirant dans ${reste} s : plus d'annonces du routeur"
fi
joints=0; cibles="${destinations//,/ }"; [[ -z "$cibles" ]] && cibles=$passerelle
codes_admis="0|1|2"
for cible in $cibles; do
    executer _reponse ping -6 -n -c 3 -i 0.3 -W 2 "$cible"
    if (( code_retour == 0 )); then joints=$((joints + 1)); else signaler $CRITICAL "${cible%%%*} ne répond pas en IPv6"; fi
done
mesure adresses_publiques "$globales"
mesure destinations_jointes "$joints"
conclure "${globales} adresse(s) publique(s), route par ${passerelle:-liaison directe}, ${joints} destination(s) jointe(s)"
