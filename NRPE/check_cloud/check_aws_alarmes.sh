#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_aws_alarmes.sh
# Description : Reprend dans Centreon les alarmes Amazon CloudWatch
#               déclenchées, et repère celles qui ne préviennent plus personne
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_aws_alarmes.sh [-r <valeur>] [-P <valeur>]
#               [-c <valeur>] [-f <valeur>] [-s] [-a] [-E <valeur>] [-t <n>]
#               [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Les alarmes qui pilotent la mise à l'échelle automatique (TargetTracking) se
# déclenchent en fonctionnement normal : elles sont écartées d'office.
#
# Actions IAM à autoriser : cloudwatch:DescribeAlarms.
#
# Contrôles :
#   - Alarme déclenchée, simple ou composite → CRITICAL, ou WARNING si -c est
#     donné et ne la désigne pas
#   - Alarme sans données suffisantes (-s) → WARNING
#   - Alarme aux actions désactivées (-a) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/aws_credentials.conf ;
# facultatif) :
#   AWS_ACCESS_KEY_ID="AKIAIOSFODNN7EXAMPLE"
#   AWS_SECRET_ACCESS_KEY="xxxxxxxxxxxx"
#   AWS_DEFAULT_REGION="eu-west-3"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Seules les alarmes de production sont critiques :
#   ./check_aws_alarmes.sh -r eu-west-3 -c '^prod-'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_aws_alarmes.sh -r $ARG1$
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
critique=""
prefixe_alarme=""
sans_donnees=0
muettes=0
exclusion=""
delai=10
fichier_creds="/etc/centreon/aws_credentials.conf"
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -r  Région (défaut : celle du fichier d'identifiants ou du profil)
  -P  Profil du client aws, à la place du fichier d'identifiants
  -c  Expression régulière des alarmes à remonter en CRITICAL (défaut : toutes)
  -f  Début du nom des alarmes à lire (défaut : toutes)
  -s  Signaler aussi les alarmes sans données suffisantes
  -a  Signaler les alarmes dont les actions sont désactivées
  -E  Expression régulière des alarmes à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
  -C  Fichier d'identifiants (défaut /etc/centreon/aws_credentials.conf)
AIDE
}

while getopts "r:P:c:f:saE:t:C:h" opt; do
    case $opt in
        r) region="$OPTARG" ;;
        P) profil="$OPTARG" ;;
        c) critique="$OPTARG" ;;
        f) prefixe_alarme="$OPTARG" ;;
        s) sans_donnees=1 ;;
        a) muettes=1 ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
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

prefixe="CloudWatch"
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

options_alarmes=(--alarm-types MetricAlarm CompositeAlarm)
[[ -n "$prefixe_alarme" ]] && options_alarmes+=(--alarm-name-prefix "$prefixe_alarme")
lire_aws alarmes cloudwatch describe-alarms "${options_alarmes[@]}"
suivies=0; declenchees=0; aveugles=0
while IFS="$SEP" read -r nom statut actions motif; do
    [[ -z "$nom" ]] && continue
    [[ "$nom" == TargetTracking-* ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    suivies=$((suivies + 1))
    case $statut in
        ALARM)
            declenchees=$((declenchees + 1))
            gravite=$CRITICAL
            [[ -n "$critique" && ! "$nom" =~ $critique ]] && gravite=$WARNING
            signaler "$gravite" "${nom} : ${motif:0:120}" ;;
        INSUFFICIENT_DATA)
            aveugles=$((aveugles + 1))
            (( sans_donnees == 1 )) && signaler $WARNING "${nom} : données insuffisantes" ;;
    esac
    (( muettes == 1 )) && [[ "$actions" == "false" ]] && signaler $WARNING "${nom} : actions désactivées"
done < <(jq -r '(.MetricAlarms[]?, .CompositeAlarms[]?) | [.AlarmName, .StateValue, (.ActionsEnabled | tostring), ((.StateReason // "sans motif") | gsub("[\n\r]"; " "))] | join("\u001f")' <<< "$alarmes")
wait $! || lecture_ratee
(( suivies == 0 )) && signaler $UNKNOWN "aucune alarme ne correspond dans cette région"
mesure alarmes_declenchees "$declenchees"
mesure alarmes_sans_donnees "$aveugles"
conclure "${suivies} alarme(s), aucune déclenchée$( ((aveugles > 0)) && echo ", ${aveugles} sans données suffisantes")"
