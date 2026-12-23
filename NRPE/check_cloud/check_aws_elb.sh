#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_aws_elb.sh
# Description : Surveille les répartiteurs de charge AWS (ALB, NLB, GWLB) :
#               état et cibles saines de chaque groupe
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_aws_elb.sh [-r <valeur>] [-P <valeur>] [-n <n>]
#               [-E <valeur>] [-t <n>] [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand toutes les cibles d'un groupe sont en échec, un ALB leur envoie quand
# même le trafic : le site répond par moments, sans que rien ne soit arrêté.
#
# Actions IAM à autoriser : elasticloadbalancing:DescribeLoadBalancers,
# elasticloadbalancing:DescribeTargetGroups,
# elasticloadbalancing:DescribeTargetHealth.
#
# Contrôles :
#   - Groupe sans assez de cibles saines → CRITICAL ; une partie des cibles en
#     échec → WARNING
#   - Groupe vide, rattaché à un répartiteur → WARNING
#   - Répartiteur hors de l'état actif : en échec → CRITICAL, dégradé → WARNING
#   - Groupe rattaché à aucun répartiteur, ou de type Lambda → ignoré
#
# Fichier d'identifiants (-C, défaut /etc/centreon/aws_credentials.conf ;
# facultatif) :
#   AWS_ACCESS_KEY_ID="AKIAIOSFODNN7EXAMPLE"
#   AWS_SECRET_ACCESS_KEY="xxxxxxxxxxxx"
#   AWS_DEFAULT_REGION="eu-west-3"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Au moins deux cibles saines partout :
#   ./check_aws_elb.sh -r eu-west-3 -n 2
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_aws_elb.sh -r $ARG1$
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
minimum=1
exclusion=""
delai=10
fichier_creds="/etc/centreon/aws_credentials.conf"
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -r  Région (défaut : celle du fichier d'identifiants ou du profil)
  -P  Profil du client aws, à la place du fichier d'identifiants
  -n  Cibles saines sous lesquelles un groupe est CRITICAL (défaut 1)
  -E  Expression régulière des groupes et répartiteurs à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
  -C  Fichier d'identifiants (défaut /etc/centreon/aws_credentials.conf)
AIDE
}

while getopts "r:P:n:E:t:C:h" opt; do
    case $opt in
        r) region="$OPTARG" ;;
        P) profil="$OPTARG" ;;
        n) minimum="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in minimum delai; do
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

prefixe="ELB"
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

# Même commande aws sur plusieurs ressources, huit à la fois. Entrée : une valeur
# par ligne, ajoutée en dernier argument ; réponses dans « dossier », lot.1, lot.2…
lire_aws_lot() {
    local valeur_lot rang_lot=0
    echeance
    rm -f "${dossier}"/lot.*
    while IFS= read -r valeur_lot; do
        [[ -z "$valeur_lot" ]] && continue
        rang_lot=$((rang_lot + 1))
        (( rang_lot > 8 )) && wait -n
        # shellcheck disable=SC2086 # plusieurs valeurs séparées par des espaces : volontaire
        timeout "$reste_temps" aws "${options_aws[@]}" "$@" $valeur_lot > "${dossier}/lot.${rang_lot}" 2>"${dossier}/erreurs.${rang_lot}" &
    done
    wait
    (( rang_lot == 0 )) && return 0
    for ((; rang_lot > 0; rang_lot--)); do
        jq -e 'type == "object"' "${dossier}/lot.${rang_lot}" >/dev/null 2>&1 && continue
        echo "UNKNOWN - ${prefixe} : « $1 $2 » en échec ($(tr '\n|' ' /' < "${dossier}/erreurs.${rang_lot}" | sed 's/  */ /g; s/^ //; s/^aws: \[ERROR\]: //; s/^An error occurred //' | cut -c1-170))"
        exit $UNKNOWN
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

lire_aws repartiteurs elbv2 describe-load-balancers
nb_repartiteurs=0
while IFS="$SEP" read -r nom statut motif; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    nb_repartiteurs=$((nb_repartiteurs + 1))
    case $statut in
        active|provisioning) ;;
        active_impaired) signaler $WARNING "répartiteur ${nom} dégradé${motif:+ (${motif})}" ;;
        *) signaler $CRITICAL "répartiteur ${nom} : ${statut}${motif:+ (${motif})}" ;;
    esac
done < <(jq -r '.LoadBalancers[]? | [.LoadBalancerName, .State.Code, .State.Reason // ""] | join("\u001f")' <<< "$repartiteurs")
wait $! || lecture_ratee
(( nb_repartiteurs == 0 )) && { signaler $UNKNOWN "aucun répartiteur dans cette région"; conclure ""; }

lire_aws groupes elbv2 describe-target-groups
mapfile -t liste < <(jq -r '.TargetGroups[]? | select((.LoadBalancerArns | length) > 0 and .TargetType != "lambda") | .TargetGroupName + "\u001f" + .TargetGroupArn' <<< "$groupes")
[[ -n "$exclusion" ]] && mapfile -t liste < <((( ${#liste[@]} > 0 )) && printf '%s\n' "${liste[@]}" | awk -F"$SEP" -v motif="${exclusion//\\/\\\\}" '$1 !~ motif')
lire_aws_lot elbv2 describe-target-health --target-group-arn < <(printf '%s\n' "${liste[@]#*"$SEP"}")
saines_total=0; cibles_total=0
for i in "${!liste[@]}"; do
    nom=${liste[$i]%%"$SEP"*}
    IFS="$SEP" read -r saines echec attente motif < <(jq -r '[.TargetHealthDescriptions[]?.TargetHealth] | [([.[] | select(.State == "healthy")] | length), ([.[] | select(.State == "unhealthy" or .State == "unhealthy.draining" or .State == "unavailable")] | length), ([.[] | select(.State == "initial" or .State == "unused")] | length), ([.[] | select(.State == "unhealthy") | .Description // .Reason // empty] | first // "")] | map(tostring) | join("\u001f")' "${dossier}/lot.$((i + 1))")
    wait $! || lecture_ratee
    saines_total=$((saines_total + saines)); cibles_total=$((cibles_total + saines + echec + attente))
    if (( saines + echec + attente == 0 )); then signaler $WARNING "groupe ${nom} : aucune cible"
    elif (( saines < ${minimum%.*} )); then signaler $CRITICAL "groupe ${nom} : ${saines} cible(s) saine(s) sur $((saines + echec + attente))${motif:+ (${motif})}"
    elif (( echec > 0 )); then signaler $WARNING "groupe ${nom} : ${echec} cible(s) en échec sur $((saines + echec + attente))${motif:+ (${motif})}"; fi
done
mesure cibles_saines "$saines_total"
mesure cibles "$cibles_total"
conclure "${nb_repartiteurs} répartiteur(s), ${#liste[@]} groupe(s), ${saines_total} cible(s) saine(s) sur ${cibles_total}"
