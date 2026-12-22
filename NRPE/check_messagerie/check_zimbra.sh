#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_zimbra.sh
# Description : Contrôle les services d'un serveur de messagerie Zimbra
#               (zmcontrol status) : service arrêté et composant en cause
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_zimbra.sh [-u <valeur>] [-b <valeur>] [-x <valeur>]
#               [-m <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Zimbra est un assemblage d'une dizaine de services : LDAP, Postfix, Jetty,
# Amavis, antivirus… zmcontrol les connaît tous et nomme le composant arrêté
# sous chacun. Il est lent (10 à 30 s) : un contrôle toutes les cinq à dix
# minutes suffit.
#
# Autoriser la commande : centreon-engine ALL=(zimbra) NOPASSWD:
# /opt/zimbra/bin/zmcontrol status
#
# Contrôles :
#   - service arrêté → CRITICAL, avec le composant en cause ; service mineur
#     (-m) → WARNING
#   - zmcontrol sans réponse en -t secondes → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_zimbra]=/usr/lib/nagios/plugins/check_zimbra.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

utilisateur="zimbra"
commande_zimbra="/opt/zimbra/bin/zmcontrol"
exclusion=""
mineurs="^(logger|stats|snmp|spell|convertd)$"
delai=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Compte de Zimbra (défaut zimbra)
  -b  Chemin de zmcontrol (défaut /opt/zimbra/bin/zmcontrol)
  -x  Expression régulière des services à ignorer
  -m  Services dont l'arrêt ne vaut que WARNING (défaut
      ^(logger|stats|snmp|spell|convertd)\$)
  -t  Délai maximum en secondes (défaut 50)
AIDE
}

while getopts "u:b:x:m:t:h" opt; do
    case $opt in
        u) utilisateur="$OPTARG" ;;
        b) commande_zimbra="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        m) mineurs="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in timeout awk; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Zimbra"
etat=$OK
problemes=()
perfdata=""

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

sortie=$(timeout "$delai" sudo -n -u "$utilisateur" "$commande_zimbra" status 2>&1)
retour=$?
(( retour == 124 )) && { echo "UNKNOWN - ${prefixe} : zmcontrol sans réponse en ${delai} s"; exit $UNKNOWN; }
grep -qE '^[[:space:]]+[a-zA-Z].*[[:space:]](Running|Stopped)[[:space:]]*$' <<< "$sortie" || { echo "UNKNOWN - ${prefixe} : état illisible ($(grep -m1 . <<< "$sortie" | tr '|' '/' | cut -c1-140))"; exit $UNKNOWN; }
total=0; arretes=0
while IFS="$SEP" read -r nom statut detail; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    [[ "$statut" == "Running" ]] && continue
    arretes=$((arretes + 1))
    niveau=$CRITICAL
    [[ -n "$mineurs" && "$nom" =~ $mineurs ]] && niveau=$WARNING
    signaler "$niveau" "service ${nom} arrêté${detail:+ (${detail})}"
# Sous un service arrêté : « zmconfigd is not running. »
done < <(awk -v sep="$SEP" '
    function rendre() { if (n != "") print n sep e sep d }
    / (Running|Stopped)[ \t]*$/ && /^[ \t]/ { rendre(); e = $NF; n = $0; sub(/^[ \t]+/, "", n); sub(/[ \t]+(Running|Stopped)[ \t]*$/, "", n); d = ""; next }
    / is not running/ { t = $1; d = d (d == "" ? "" : ", ") t }
    END { rendre() }' <<< "$sortie")
mesure services "$total"
mesure services_arretes "$arretes" "" "" 1
conclure "${total} service(s) en marche"
