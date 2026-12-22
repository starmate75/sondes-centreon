#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ollama.sh
# Description : Supervise un serveur de modèles de langage Ollama : réponse,
#               modèles exigés, modèles en mémoire et part calculée par le
#               processeur
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_ollama.sh <ip> [-p <n>] [-S] [-k] [-e <valeur>]
#               [-g <n>] [-m <valeur>] [-w <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand la mémoire graphique manque, Ollama place une partie du modèle en
# mémoire centrale : tout fonctionne encore, dix fois plus lentement. L'option
# -g révèle ce repli, souvent provoqué par un second modèle chargé.
#
# Contrôles :
#   - injoignable → CRITICAL
#   - modèle exigé (-e) absent → CRITICAL
#   - modèle chargé à moins de -g % en mémoire graphique (facultatif) → WARNING
#   - modèle interrogé (-m) : échec → CRITICAL ; réponse en ≥ -w ms (défaut
#     10000) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_ollama.sh 192.0.2.10
#
#   Modèle interrogé, délai de chargement compris :
#   ./check_ollama.sh 192.0.2.10 -m mistral:7b -t 40
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_ollama.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=11434
https=0
insecure=0
exiges=""
part_gpu=0
modele=""
temps_warning=10000
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Ollama (premier argument)
  -p  Port (défaut 11434)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -e  Modèles qui doivent être installés, séparés par des virgules (exemple :
      mistral:7b)
  -g  Part minimale d'un modèle chargé en mémoire graphique, en % (défaut 0 :
      pas de contrôle)
  -m  Modèle à interroger vraiment (une réponse d'un jeton ; facultatif)
  -w  Temps de cette réponse avant WARNING, en ms (défaut 10000)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Ske:g:m:w:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        e) exiges="$OPTARG" ;;
        g) part_gpu="$OPTARG" ;;
        m) modele="$OPTARG" ;;
        w) temps_warning="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port part_gpu temps_warning delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Ollama ${hote}"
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

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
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

appel_json "/api/version" reponse
version=$(jq -r '.version // "?"' <<< "$reponse")
appel_json "/api/tags" modeles
IFS=',' read -r -a liste <<< "$exiges"
for nom in "${liste[@]}"; do
    jq -e --arg n "$nom" 'any(.models[]?; .name == $n or .name == $n + ":latest")' <<< "$modeles" >/dev/null || signaler $CRITICAL "modèle ${nom} absent"
done
texte=""
if [[ -n "$modele" ]]; then
    debut=$(date +%s%N)
    appel_json "/api/generate" reponse "400 404 500 503" -d "$(jq -n --arg m "$modele" '{model: $m, prompt: "OK", stream: false, options: {num_predict: 1}}')"
    temps=$(( ($(date +%s%N) - debut) / 1000000 ))
    if [[ "$code_http" != "200" ]]; then signaler $CRITICAL "modèle ${modele} muet ($(jq -r '.error // "sans détail"' <<< "$reponse" | tr '\n' ' ' | cut -c1-120))"
    else
        comparer "$temps" "$temps_warning" "" "modèle ${modele} : réponse en ${temps} ms"
        mesure temps_reponse "$temps" ms "$temps_warning"
        texte=", ${modele} répond en ${temps} ms"
    fi
fi
# Lu après la demande : le modèle interrogé vient d'être chargé
appel_json "/api/ps" charges
en_memoire=0; memoire=0
while IFS="$SEP" read -r nom taille graphique; do
    [[ -z "$nom" ]] && continue
    en_memoire=$((en_memoire + 1)); memoire=$((memoire + taille))
    part=0
    (( taille > 0 )) && part=$((graphique * 100 / taille))
    (( part < ${part_gpu%.*} )) && signaler $WARNING "modèle ${nom} à ${part} % seulement en mémoire graphique"
done < <(jq -r '.models[]? | [.name, .size // 0, .size_vram // 0] | map(tostring) | join("\u001f")' <<< "$charges")
installes=$(jq '.models | length' <<< "$modeles")
mesure modeles "$installes"
mesure modeles_charges "$en_memoire"
mesure memoire_des_modeles "$memoire" B
conclure "version ${version}, ${installes} modèle(s) installé(s), ${en_memoire} en mémoire${texte}"
