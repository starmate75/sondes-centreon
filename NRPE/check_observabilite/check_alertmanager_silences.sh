#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_alertmanager_silences.sh
# Description : Repère les silences dangereux d'Alertmanager : trop longs, trop
#               larges ou posés sans commentaire, qui rendent la supervision
#               muette
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_alertmanager_silences.sh <ip> [-p <n>] [-S] [-k]
#               [-j <n>] [-x <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un silence posé pour une intervention d'une heure avec une échéance à un an
# reste invisible : les alertes concernées ne préviennent plus personne, et
# aucun tableau de bord n'affiche leur absence. Même constat pour un silence
# dont la condition couvre tout.
#
# Contrôles :
#   - silence actif couvrant toutes les alertes (aucune condition sélective) →
#     CRITICAL
#   - silence actif dont l'échéance dépasse -j jours (défaut 7) → WARNING, avec
#     son auteur
#   - silence actif sans commentaire → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_alertmanager_silences.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_alertmanager_silences.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=9093
https=0
insecure=0
jours=7
exclusion=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Alertmanager silences (premier argument)
  -p  Port (défaut 9093)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -j  Durée restante au-delà de laquelle un silence est jugé trop long, en
      jours (défaut 7)
  -x  Expression régulière des silences à ignorer, sur leur commentaire
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skj:x:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        j) jours="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port jours delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Alertmanager silences ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
perfdata=""

# Interroge une route et range le corps dans la variable nommée $2 ; code HTTP
# dans code_http. Appelée hors sous-shell pour que ses exit terminent la sonde.
# $3 : codes HTTP tolérés en plus de 200 ; ensuite : arguments curl
appel() {
    local contenu_appel retour_appel reste_appel=$((BUDGET - SECONDS))
    (( reste_appel < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    (( reste_appel > delai )) && reste_appel=$delai
    contenu_appel=$(curl -s -S --max-time "$reste_appel" "${options_curl[@]}" -w '\n%{http_code}' "${@:4}" "${base_url}$1" 2>&1)
    retour_appel=$?
    if (( retour_appel != 0 )); then
        echo "CRITICAL - ${prefixe} : injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $CRITICAL
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), authentification exigée"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, port, chemin ou version à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $CRITICAL ;;
    esac
}

# Comme appel, mais exige une réponse JSON
appel_json() {
    appel "$@"
    jq -e 'type' <<< "${!2}" >/dev/null 2>&1 && return 0
    echo "UNKNOWN - ${prefixe} : réponse illisible sur ${1%%\?*} (JSON attendu)"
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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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

appel_json "/api/v2/silences" silences
maintenant=$(date +%s)
actifs=0; longs=0; larges=0
while IFS="$SEP" read -r fin auteur commentaire conditions selectives; do
    [[ -z "$fin" ]] && continue
    [[ -n "$exclusion" && "$commentaire" =~ $exclusion ]] && continue
    actifs=$((actifs + 1))
    reste=$(( $(date -d "$fin" +%s) - maintenant ))
    if (( selectives == 0 )); then
        larges=$((larges + 1))
        signaler $CRITICAL "silence total posé par ${auteur} (${conditions}), encore $(duree "$reste")"
    elif (( reste > ${jours%.*} * 86400 )); then
        longs=$((longs + 1))
        signaler $WARNING "silence de ${auteur} sur ${conditions}, encore $(duree "$reste")"
    fi
    [[ -z "${commentaire// /}" ]] && signaler $WARNING "silence de ${auteur} sur ${conditions} sans commentaire"
done < <(jq -r '.[] | select(.status.state == "active")
    # Une condition qui accepte tout (.*, .+, chaîne vide niée) ne sélectionne rien
    | [.endsAt, (.createdBy // "?"), (.comment // "" | gsub("\n"; " ")),
       ([.matchers[] | .name + (if (if .isEqual == null then true else .isEqual end) then (if .isRegex then "=~" else "=" end) else (if .isRegex then "!~" else "!=" end) end) + .value] | join(",") | .[0:120]),
       ([.matchers[] | (if .isEqual == null then true else .isEqual end) as $egal
         | select((.isRegex and $egal and (.value | test("^\\^?\\.[*+]\\$?$"))) or (($egal | not) and .value == "") | not)] | length)]
    | map(tostring) | join("\u001f")' <<< "$silences")

mesure silences_actifs "$actifs"
mesure silences_longs "$longs" "" 1
mesure silences_totaux "$larges" "" "" 1
conclure "${actifs} silence(s) actif(s), aucun trop long ni trop large"
