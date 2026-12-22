#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_lldp.sh
# Description : Compare le raccordement réseau d'un serveur, lu par LLDP, à
#               celui qui est attendu : commutateur et port
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_lldp.sh [-v <valeur>] [-n <n>] [-D] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Après une intervention en salle, les deux câbles d'un serveur redondant
# arrivent sur le même commutateur. Tout marche, jusqu'à sa prochaine mise à
# jour. Le commutateur annonce son nom et son port toutes les trente secondes ;
# il suffit de l'écouter.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - voisin différent de celui attendu par -v, ou absent → CRITICAL
#   - avec -D, tous les liens vers un seul commutateur → WARNING
#   - moins de -n voisins (défaut 1) → WARNING
#   - lldpd arrêté → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur relié à deux commutateurs :
#   ./check_lldp.sh -v eno1=sw-a:Gi1/0/12,eno2=sw-b:Gi1/0/12 -D
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_lldp]=/usr/bin/sudo /usr/lib/nagios/plugins/check_lldp.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

voisins=""
minimum=1
deux=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -v  Raccordements attendus, séparés par des virgules : interface=commutateur
      ou interface=commutateur:port
  -n  Nombre minimal de voisins vus (défaut 1)
  -D  Exiger au moins deux commutateurs différents
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "v:n:Dt:h" opt; do
    case $opt in
        v) voisins="$OPTARG" ;;
        n) minimum="$OPTARG" ;;
        D) deux=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in minimum delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in lldpctl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="LLDP"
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
executer brut lldpctl -f json0
liste=$(jq -r '.lldp[0].interface[]? | select((.via // "LLDP") != "" ) | [.name, (.chassis[0].name[0].value // .chassis[0].id[0].value // "inconnu"), (.port[0].id[0].value // ""), (.port[0].descr[0].value // "")] | join("\u001f")' <<< "$brut" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : réponse de lldpctl illisible"; exit $UNKNOWN; }
total=$(grep -c . <<< "$liste"); detail=""
while IFS="$SEP" read -r carte commutateur port libelle; do [[ -n "$carte" ]] && detail+="${detail:+, }${carte} sur ${commutateur} ${libelle:-$port}"; done <<< "$liste"
for a in ${voisins//,/ }; do
    carte=${a%%=*}; voulu=${a#*=}; port_voulu=""; [[ "$voulu" == *:* && ! "$voulu" =~ ^([0-9a-fA-F]{2}:){5} ]] && { port_voulu=${voulu#*:}; voulu=${voulu%%:*}; }
    trouve=0; vu=""
    while IFS="$SEP" read -r c commutateur port libelle; do
        [[ "$c" == "$carte" ]] || continue
        vu="${commutateur} ${libelle:-$port}"
        [[ "${commutateur,,}" == "${voulu,,}" || "${commutateur,,}" == "${voulu,,}."* ]] && [[ -z "$port_voulu" || "$port" == "$port_voulu" || "$libelle" == "$port_voulu" ]] && trouve=1
    done <<< "$liste"
    (( trouve == 1 )) || signaler $CRITICAL "${carte} : ${vu:-aucun voisin} au lieu de ${voulu}${port_voulu:+ ${port_voulu}}"
done
comparer_bas=${minimum%.*}; (( total < comparer_bas )) && signaler $WARNING "${total} voisin(s) vu(s) pour ${minimum} attendu(s)"
differents=$(cut -d"$SEP" -f2 <<< "$liste" | sort -u | grep -c .)
(( deux == 1 && total > 0 && differents < 2 )) && signaler $WARNING "tous les liens vont vers le même commutateur ($(cut -d"$SEP" -f2 <<< "$liste" | head -n 1))"
mesure voisins "$total"
mesure commutateurs "$differents"
conclure "${total} voisin(s) : ${detail}"
