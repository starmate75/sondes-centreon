#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ubuntu_pro.sh
# Description : Contrôle l'abonnement Ubuntu Pro d'une machine : rattachement,
#               expiration du contrat, services ESM et Livepatch actifs
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_ubuntu_pro.sh [-w <n>] [-c <n>] [-s <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Passé cinq ans, une version LTS n'est plus corrigée que par ESM. Sans
# rattachement, apt affiche « 0 mise à jour » alors que des dizaines de
# correctifs existent, réservés aux abonnés.
#
# Contrôles :
#   - machine non rattachée → CRITICAL
#   - contrat expirant dans moins de -w / -c jours (défaut 45 / 15)
#   - service exigé par -s désactivé ou en erreur → CRITICAL ; non disponible
#     sur cette version → ignoré
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Avec les correctifs du noyau à chaud :
#   ./check_ubuntu_pro.sh -s esm-infra,esm-apps,livepatch
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_ubuntu_pro]=/usr/lib/nagios/plugins/check_ubuntu_pro.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

seuil_warning=45
seuil_critical=15
services="esm-infra,esm-apps"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Fin de contrat avant WARNING, en jours (défaut 45)
  -c  Fin de contrat avant CRITICAL, en jours (défaut 15)
  -s  Services exigés, séparés par des virgules (défaut esm-infra,esm-apps)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "w:c:s:t:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        s) services="$OPTARG" ;;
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
for outil in pro jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Ubuntu Pro"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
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

executer rapport pro status --all --format json
jq -e '.services | type == "array" and length > 0' <<< "$rapport" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : réponse illisible"; exit $UNKNOWN; }
if [[ "$(jq -r '.attached' <<< "$rapport")" != "true" ]]; then signaler $CRITICAL "machine non rattachée à un abonnement"; conclure ""; fi
IFS="$SEP" read -r contrat fin < <(jq -r '[(.contract.name // "sans nom"), (.expires // "")] | map(tostring) | join("\u001f")' <<< "$rapport")
wait $! || lecture_ratee
reste=""
if [[ -n "$fin" && "$fin" != 9999* ]]; then
    reste=$(( ($(date -d "$fin" +%s) - $(date +%s)) / 86400 ))
    if (( reste < ${seuil_critical%.*} )); then signaler $CRITICAL "contrat expirant dans ${reste} j"
    elif (( reste < ${seuil_warning%.*} )); then signaler $WARNING "contrat expirant dans ${reste} j"; fi
fi
actifs=0
while IFS="$SEP" read -r nom disponible situation; do
    [[ -z "$nom" ]] && continue
    [[ "$situation" == "enabled" ]] && { actifs=$((actifs + 1)); continue; }
    [[ ",${services}," == *",${nom},"* && "$disponible" == "yes" ]] && signaler $CRITICAL "service ${nom} : ${situation/disabled/désactivé}"
done < <(jq -r '.services[] | [.name, .available, (.status // "inconnu")] | map(tostring) | join("\u001f")' <<< "$rapport")
wait $! || lecture_ratee
[[ -n "$reste" ]] && mesure jours_restants "$reste" "" "${seuil_warning}:" "${seuil_critical}:"
mesure services_actifs "$actifs"
conclure "rattachée à « ${contrat} », ${actifs} service(s) actif(s)${reste:+, encore ${reste} j}"
