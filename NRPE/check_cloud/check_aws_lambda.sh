#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_aws_lambda.sh
# Description : Surveille les fonctions AWS Lambda : part d'exécutions en
#               erreur, exécutions refusées et fonctions hors d'état
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_aws_lambda.sh [-r <valeur>] [-P <valeur>] [-w <n>]
#               [-c <n>] [-n <n>] [-m <n>] [-E <valeur>] [-t <n>] [-C <valeur>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une fonction appelée de façon asynchrone échoue sans que personne ne reçoive
# l'erreur : seules ses mesures la révèlent.
#
# Actions IAM à autoriser : lambda:ListFunctions, cloudwatch:GetMetricData.
#
# Contrôles :
#   - Part d'exécutions en erreur, par fonction
#   - Exécutions refusées faute de capacité (throttles) → WARNING
#   - Fonction en échec de création ou de mise à jour → CRITICAL ; inactive →
#     rien, AWS la réveille à l'appel
#
# Fichier d'identifiants (-C, défaut /etc/centreon/aws_credentials.conf ;
# facultatif) :
#   AWS_ACCESS_KEY_ID="AKIAIOSFODNN7EXAMPLE"
#   AWS_SECRET_ACCESS_KEY="xxxxxxxxxxxx"
#   AWS_DEFAULT_REGION="eu-west-3"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Sur les dernières 24 heures :
#   ./check_aws_lambda.sh -r eu-west-3 -m 1440
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_aws_lambda.sh -r $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

region=""
profil=""
erreur_warn=5
erreur_crit=20
minimum=10
minutes=60
exclusion=""
delai=10
fichier_creds="/etc/centreon/aws_credentials.conf"
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -r  Région (défaut : celle du fichier d'identifiants ou du profil)
  -P  Profil du client aws, à la place du fichier d'identifiants
  -w  Exécutions en erreur en %, WARNING (défaut 5)
  -c  Exécutions en erreur en %, CRITICAL (défaut 20)
  -n  Exécutions sous lesquelles la part d'erreurs n'est pas jugée (défaut 10)
  -m  Durée observée en minutes (défaut 60)
  -E  Expression régulière des fonctions à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
  -C  Fichier d'identifiants (défaut /etc/centreon/aws_credentials.conf)
AIDE
}

while getopts "r:P:w:c:n:m:E:t:C:h" opt; do
    case $opt in
        r) region="$OPTARG" ;;
        P) profil="$OPTARG" ;;
        w) erreur_warn="$OPTARG" ;;
        c) erreur_crit="$OPTARG" ;;
        n) minimum="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in erreur_warn erreur_crit minimum minutes delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in aws jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi

prefixe="Lambda"
# Le client aws lit ses identifiants dans l'environnement, jamais en argument
if [[ -n "$profil" ]]; then
    unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
    export AWS_PROFILE="$profil"
else
    for variable in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_DEFAULT_REGION; do
        [[ -n "${!variable:-}" ]] && export "${variable?}"
    done
fi
export AWS_MAX_ATTEMPTS=2 AWS_PAGER=""
options_aws=(--output json --cli-connect-timeout "$delai" --cli-read-timeout "$delai")
[[ -n "$region" ]] && options_aws+=(--region "$region")
dossier=$(mktemp -d) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -rf "$dossier"' EXIT
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Part de $1 dans $2, en pourcentage à une décimale
pourcent() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", (b > 0) ? a * 100 / b : 0 }'
}

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Secondes encore disponibles, rangées dans « reste_temps » ; termine la sonde à zéro
echeance() {
    reste_temps=$((BUDGET - SECONDS))
    (( reste_temps > 0 )) && return
    echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"
    exit $UNKNOWN
}

# Lance le client aws et range sa réponse JSON dans la variable nommée $1.
# Un refus d'AWS n'est pas une panne de la ressource : UNKNOWN
lire_aws() {
    local sortie_aws retour_aws motif_aws
    echeance
    sortie_aws=$(timeout "$reste_temps" aws "${options_aws[@]}" "${@:2}" 2>"${dossier}/erreurs")
    retour_aws=$?
    # Le client n'écrit rien quand la liste est vide
    if (( retour_aws == 0 )) && jq -e 'type == "object"' <<< "${sortie_aws:={\}}" >/dev/null 2>&1; then
        printf -v "$1" '%s' "$sortie_aws"
        return 0
    fi
    motif_aws=$(tr '\n|' ' /' < "${dossier}/erreurs" | sed 's/  */ /g; s/^ //; s/^aws: \[ERROR\]: //; s/^An error occurred //' | cut -c1-170)
    case $motif_aws in
        *AccessDenied*|*UnauthorizedOperation*|*"not authorized"*) echo "UNKNOWN - ${prefixe} : droit manquant pour « $2 $3 » (${motif_aws})" ;;
        *) echo "UNKNOWN - ${prefixe} : « $2 $3 » en échec (${motif_aws:-code ${retour_aws}})" ;;
    esac
    exit $UNKNOWN
}

# Lit des mesures CloudWatch dans le tableau « mesures », clé « ressource/Mesure ».
# $1 espace, $2 dimension, $3 minutes à couvrir, $4 période en secondes, puis
# « Mesure:Statistique ». Entrée : une ressource par ligne. Sum est cumulé sur la
# durée, les autres statistiques donnent la valeur la plus récente
declare -A mesures=()
lire_mesures() {
    local reponse_mesures cle_mesure valeur_mesure morceau fin_mesures
    fin_mesures=$(date +%s)
    rm -f "${dossier}"/requete.*
    jq -Rnc --arg espace "$1" --arg dimension "$2" --argjson periode "$4" '
        [inputs | select(. != "")] as $r | [$r[] as $n | $ARGS.positional[] | split(":") | {n: $n, m: .[0], s: .[1]}] | to_entries
        | map({Id: "m\(.key)", Label: "\(.value.s)/\(.value.n)/\(.value.m)", MetricStat: {Metric: {Namespace: $espace, MetricName: .value.m, Dimensions: [{Name: $dimension, Value: .value.n}]}, Period: $periode, Stat: .value.s}})
        | range(0; length; 500) as $i | .[$i:$i + 500]' --args "${@:5}" | split -l 1 - "${dossier}/requete."
    for morceau in "${dossier}"/requete.*; do
        [[ -s "$morceau" ]] || continue
        lire_aws reponse_mesures cloudwatch get-metric-data --metric-data-queries "file://${morceau}" --start-time "$((fin_mesures - $3 * 60))" --end-time "$fin_mesures"
        while IFS="$SEP" read -r cle_mesure valeur_mesure; do
            [[ -n "$cle_mesure" ]] && mesures["$cle_mesure"]=$valeur_mesure
        done < <(jq -r '[.MetricDataResults[] | select((.Values | length) > 0)] | group_by(.Id)[]
            | (.[0].Label | split("/")) as $l | [.[].Values[]] as $v
            | ($l[1:] | join("/")) + "\u001f" + ((if $l[0] == "Sum" then ($v | add) else $v[0] end) * 1000 | round / 1000 | tostring)' <<< "$reponse_mesures")
        wait $! || lecture_ratee
    done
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

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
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

lire_aws fonctions lambda list-functions
ressources=""; suivies=0
while IFS="$SEP" read -r nom statut motif maj motif_maj; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    suivies=$((suivies + 1))
    [[ "$statut" == "Failed" ]] && signaler $CRITICAL "${nom} : hors d'état (${motif})"
    [[ "$maj" == "Failed" ]] && signaler $CRITICAL "${nom} : mise à jour échouée (${motif_maj})"
    ressources+="${nom}"$'\n'
done < <(jq -r '.Functions[]? | [.FunctionName, .State // "", .StateReasonCode // "sans motif", .LastUpdateStatus // "", .LastUpdateStatusReasonCode // "sans motif"] | join("\u001f")' <<< "$fonctions")
wait $! || lecture_ratee
(( suivies == 0 )) && { signaler $UNKNOWN "aucune fonction dans cette région"; conclure ""; }

lire_mesures AWS/Lambda FunctionName "${minutes%.*}" 300 Invocations:Sum Errors:Sum Throttles:Sum <<< "$ressources"
appels=0; erreurs=0; refus=0
while read -r nom; do
    [[ -z "$nom" ]] && continue
    n=${mesures["${nom}/Invocations"]:-0}; e=${mesures["${nom}/Errors"]:-0}; r=${mesures["${nom}/Throttles"]:-0}
    n=${n%.*}; e=${e%.*}; r=${r%.*}
    appels=$((appels + n)); erreurs=$((erreurs + e)); refus=$((refus + r))
    (( r > 0 )) && signaler $WARNING "${nom} : ${r} exécution(s) refusée(s) faute de capacité"
    (( e == 0 || n < ${minimum%.*} )) && continue
    part=$(pourcent "$e" "$n")
    comparer "$part" "$erreur_warn" "$erreur_crit" "${nom} : ${part} % d'exécutions en erreur (${e} sur ${n})"
done <<< "$ressources"
mesure executions "$appels"
mesure erreurs "$erreurs"
mesure refus "$refus"
conclure "${suivies} fonction(s), ${appels} exécution(s) en ${minutes%.*} min dont ${erreurs} en erreur"
