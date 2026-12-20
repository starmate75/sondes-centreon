#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_commande_generique.sh
# Description : Exécute une commande quelconque et transforme son résultat en
#               sonde : code retour attendu, extraction d'une valeur par regex
#               ou par chemin jq, seuils et perfdata normalisés
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_commande_generique.sh -C <commande> [-r <regex>] [-j <chemin_jq>]
#               [-w <warn>] [-c <crit>] [-e <valeur_attendue>] [-R <code_attendu>]
#               [-n <nom_metrique>] [-l <libelle>] [-U <unite>] [-x <diviseur>]
#               [-i] [-s] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

commande=""
regex=""
chemin_jq=""
seuil_warning=""
seuil_critical=""
valeur_attendue=""
code_attendu=""
nom_metrique="valeur"
libelle=""
unite=""
diviseur=""
inverser=0
afficher_sortie=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -C <commande> [options]

  -C  Commande à exécuter (obligatoire)
  -r  Regex étendue dont le premier groupe capture la valeur
  -j  Chemin jq de la valeur, si la commande produit du JSON
  -w  Seuil warning
  -c  Seuil critical
  -e  Valeur attendue (comparaison de chaîne, CRITICAL si différente)
  -R  Code retour attendu de la commande (défaut : 0 si aucune extraction demandée)
  -n  Nom de la métrique perfdata (défaut valeur)
  -l  Libellé affiché dans la sortie
  -U  Unité ajoutée au perfdata
  -x  Diviseur appliqué à la valeur
  -i  Inverser les seuils (alerte si la valeur est INFÉRIEURE au seuil)
  -s  Afficher la première ligne de sortie de la commande
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "C:r:j:w:c:e:R:n:l:U:x:t:ish" opt; do
    case $opt in
        C) commande="$OPTARG" ;;
        r) regex="$OPTARG" ;;
        j) chemin_jq="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        e) valeur_attendue="$OPTARG" ;;
        R) code_attendu="$OPTARG" ;;
        n) nom_metrique="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        U) unite="$OPTARG" ;;
        x) diviseur="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        i) inverser=1 ;;
        s) afficher_sortie=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$commande" ]] && { echo "UNKNOWN - Commande manquante (-C)"; exit $UNKNOWN; }
[[ -n "$chemin_jq" ]] && ! command -v jq >/dev/null 2>&1 && \
    { echo "UNKNOWN - jq est requis pour l'extraction (-j)"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="$nom_metrique"
# Sans extraction ni valeur attendue, la sonde ne juge que le code retour
[[ -z "$regex" && -z "$chemin_jq" && -z "$valeur_attendue" && -z "$code_attendu" ]] && code_attendu=0

sortie=$(timeout "$delai" bash -c "$commande" 2>&1)
code_retour=$?

if [[ $code_retour -eq 124 ]]; then
    echo "CRITICAL - ${libelle} : commande interrompue après ${delai}s"
    exit $CRITICAL
fi

premiere_ligne=$(echo "$sortie" | head -1 | cut -c1-160)
detail=""
[[ $afficher_sortie -eq 1 && -n "$premiere_ligne" ]] && detail=" - ${premiere_ligne}"

if [[ -n "$code_attendu" && "$code_retour" != "$code_attendu" ]]; then
    contexte=""
    [[ -n "$premiere_ligne" ]] && contexte=" - ${premiere_ligne}"
    echo "CRITICAL - ${libelle} : code retour ${code_retour} (attendu ${code_attendu})${contexte}"
    exit $CRITICAL
fi

# Sans extraction demandée, le code retour conforme suffit
if [[ -z "$regex" && -z "$chemin_jq" && -z "$valeur_attendue" ]]; then
    echo "OK - ${libelle} : code retour ${code_retour}${detail}"
    exit $OK
fi

valeur=""
if [[ -n "$chemin_jq" ]]; then
    valeur=$(echo "$sortie" | jq -r "$chemin_jq" 2>/dev/null)
elif [[ -n "$regex" ]]; then
    # Capture native bash : un sed avec « .* » en tête serait glouton et tronquerait la valeur
    while IFS= read -r ligne; do
        if [[ "$ligne" =~ $regex ]]; then
            valeur="${BASH_REMATCH[1]:-${BASH_REMATCH[0]}}"
            break
        fi
    done <<< "$sortie"
else
    valeur=$(echo "$sortie" | head -1)
fi

if [[ -z "$valeur" || "$valeur" == "null" ]]; then
    echo "UNKNOWN - ${libelle} : aucune valeur extraite de la sortie${detail}"
    exit $UNKNOWN
fi

if [[ -n "$valeur_attendue" ]]; then
    if [[ "$valeur" == "$valeur_attendue" ]]; then
        echo "OK - ${libelle} : ${valeur}"
        exit $OK
    fi
    echo "CRITICAL - ${libelle} : ${valeur} (attendu ${valeur_attendue})"
    exit $CRITICAL
fi

if ! [[ "$valeur" =~ ^-?[0-9]+([.][0-9]+)?$ ]]; then
    echo "UNKNOWN - ${libelle} : valeur non numérique '${valeur}' et aucune valeur attendue (-e) fournie"
    exit $UNKNOWN
fi

[[ -n "$diviseur" ]] && valeur=$(awk -v v="$valeur" -v d="$diviseur" 'BEGIN{ if (d==0) exit 1; printf "%.2f", v/d }')

perfdata="'${nom_metrique}'=${valeur}${unite};${seuil_warning};${seuil_critical};0"

# Compare une valeur à un seuil dans le sens demandé
depasse() {
    local v="$1" s="$2"
    [[ -z "$s" ]] && return 1
    awk -v v="$v" -v s="$s" -v inv="$inverser" 'BEGIN { exit !(inv ? (v <= s) : (v >= s)) }'
}

if depasse "$valeur" "$seuil_critical"; then
    echo "CRITICAL - ${libelle} : ${valeur}${unite}${detail} | ${perfdata}"
    exit $CRITICAL
elif depasse "$valeur" "$seuil_warning"; then
    echo "WARNING - ${libelle} : ${valeur}${unite}${detail} | ${perfdata}"
    exit $WARNING
fi

echo "OK - ${libelle} : ${valeur}${unite}${detail} | ${perfdata}"
exit $OK
