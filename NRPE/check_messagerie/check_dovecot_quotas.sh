#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_dovecot_quotas.sh
# Description : Repère les boîtes aux lettres Dovecot proches de leur quota,
#               avant que les courriels ne soient refusés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_dovecot_quotas.sh [-S] [-w <n>] [-c <n>] [-x <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une boîte pleine renvoie les courriels à leurs expéditeurs. Son propriétaire,
# lui, ne voit rien : il croit seulement qu'on ne lui écrit plus. L'espace
# total et le nombre de messages sont contrôlés tous les deux.
#
# Avec -S, autoriser la commande : centreon-engine ALL=(root) NOPASSWD:
# /usr/bin/doveadm -f tab quota get -A
#
# Contrôles :
#   - boîte ≥ -w / -c % de son quota (défaut 90 / 100)
#   - greffon quota absent, ou comptes impossibles à énumérer → UNKNOWN
#   - aucune boîte avec un quota → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_dovecot_quotas]=/usr/lib/nagios/plugins/check_dovecot_quotas.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

sudo=0
quota_warning=90
quota_critical=100
exclusion=""
delai=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -S  Lancer doveadm par sudo
  -w  Occupation d'une boîte avant WARNING, en % (défaut 90)
  -c  Occupation d'une boîte avant CRITICAL, en % (défaut 100)
  -x  Expression régulière des comptes à ignorer
  -t  Délai maximum en secondes (défaut 50)
AIDE
}

while getopts "Sw:c:x:t:h" opt; do
    case $opt in
        S) sudo=1 ;;
        w) quota_warning="$OPTARG" ;;
        c) quota_critical="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in quota_warning quota_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in doveadm timeout awk; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Dovecot quotas"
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

commande=(timeout "$delai")
(( sudo == 1 )) && commande+=(sudo -n)
sortie=$("${commande[@]}" doveadm -f tab quota get -A 2>&1)
retour=$?
(( retour == 124 )) && { echo "UNKNOWN - ${prefixe} : lecture inachevée en ${delai} s"; exit $UNKNOWN; }
if ! grep -q $'\t%' <<< "$sortie"; then
    echo "UNKNOWN - ${prefixe} : quotas illisibles ($(grep -m1 . <<< "$sortie" | tr '|' '/' | cut -c1-160))"
    exit $UNKNOWN
fi
total=0; pire=0; hautes=0; pleines=0; liste=""
while IFS="$SEP" read -r compte taux; do
    [[ -z "$compte" ]] && continue
    [[ -n "$exclusion" && "$compte" =~ $exclusion ]] && continue
    total=$((total + 1))
    (( taux > pire )) && pire=$taux
    (( taux >= ${quota_critical%.*} )) && pleines=$((pleines + 1))
    (( taux >= ${quota_warning%.*} )) || continue
    hautes=$((hautes + 1))
    (( hautes <= 5 )) && liste+="${liste:+, }${compte} ${taux} %"
# Une ligne par limite (STORAGE, MESSAGE) : garder la plus haute de chaque compte
done < <(awk -F'\t' -v sep="$SEP" '
    /\t%/ && !entete { for (i = 1; i <= NF; i++) { t = tolower($i); if (t == "username") u = i; if (t == "limit") l = i; if (t == "%") p = i } entete = 1; next }
    entete && u && $l != "-" && $p ~ /^[0-9]+$/ { if (!($u in m) || $p + 0 > m[$u]) m[$u] = $p + 0 }
    END { for (c in m) print m[c] sep c }' <<< "$sortie" | sort -rn | awk -F"$SEP" -v sep="$SEP" '{ print $2 sep $1 }')
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune boîte avec un quota"; exit $UNKNOWN; }
(( hautes > 5 )) && liste+="…"
if (( pleines > 0 )); then signaler $CRITICAL "${pleines} boîte(s) pleine(s), ${hautes} au-delà de ${quota_warning} % : ${liste}"
elif (( hautes > 0 )); then signaler $WARNING "${hautes} boîte(s) au-delà de ${quota_warning} % : ${liste}"; fi
mesure boites "$total"
mesure boites_presque_pleines "$hautes" "" 1
mesure boites_pleines "$pleines" "" "" 1
mesure boite_la_plus_pleine "$pire" % "$quota_warning" "$quota_critical"
conclure "${total} boîte(s) avec un quota, la plus pleine à ${pire} %"
