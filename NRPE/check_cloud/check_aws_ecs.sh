#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_aws_ecs.sh
# Description : Surveille les services Amazon ECS et Fargate : tâches en
#               marche, déploiements échoués ou bloqués
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_aws_ecs.sh [-r <valeur>] [-P <valeur>] [-g <valeur>]
#               [-b <n>] [-E <valeur>] [-t <n>] [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une tâche qui plante au démarrage est relancée sans fin : le déploiement
# reste « en cours » pendant que l'ancienne version continue de répondre.
#
# Actions IAM à autoriser : ecs:ListClusters, ecs:ListServices,
# ecs:DescribeServices.
#
# Contrôles :
#   - Service sans aucune tâche en marche → CRITICAL
#   - Tâches en marche moins nombreuses que voulu, hors déploiement → WARNING
#   - Déploiement échoué → CRITICAL ; en cours depuis trop longtemps → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/aws_credentials.conf ;
# facultatif) :
#   AWS_ACCESS_KEY_ID="AKIAIOSFODNN7EXAMPLE"
#   AWS_SECRET_ACCESS_KEY="xxxxxxxxxxxx"
#   AWS_DEFAULT_REGION="eu-west-3"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Grappe de production :
#   ./check_aws_ecs.sh -r eu-west-3 -g production
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_aws_ecs.sh -r $ARG1$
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
grappe=""
blocage=30
exclusion=""
delai=10
fichier_creds="/etc/centreon/aws_credentials.conf"
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -r  Région (défaut : celle du fichier d'identifiants ou du profil)
  -P  Profil du client aws, à la place du fichier d'identifiants
  -g  Grappe à contrôler (défaut : toutes celles de la région)
  -b  Minutes au-delà desquelles un déploiement est tenu pour bloqué (défaut
      30)
  -E  Expression régulière des services à ignorer, « grappe/service »
  -t  Délai maximum par requête en secondes (défaut 10)
  -C  Fichier d'identifiants (défaut /etc/centreon/aws_credentials.conf)
AIDE
}

while getopts "r:P:g:b:E:t:C:h" opt; do
    case $opt in
        r) region="$OPTARG" ;;
        P) profil="$OPTARG" ;;
        g) grappe="$OPTARG" ;;
        b) blocage="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in blocage delai; do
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

prefixe="ECS"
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

# Fonction jq : âge d'une date Kubernetes, en secondes. jq 1.6 se décale d'une
# heure en été si le fuseau n'est pas UTC
export TZ=UTC
readonly DATES='def instant: (capture("^(?<j>[0-9]{4}-[0-9]{2}-[0-9]{2})([T ](?<h>[0-9]{2}:[0-9]{2})(?<s>:[0-9]{2})?([.][0-9]+)?)? ?(Z|UTC|(?<g>[+-])(?<o>[0-9]{2}):?(?<m>[0-9]{2}))?$") | ((.j + "T" + (.h // "00:00") + (.s // ":00") + "Z") | fromdateiso8601) - (if .g then ((.o | tonumber) * 3600 + (.m | tonumber) * 60) * (if .g == "+" then 1 else -1 end) else 0 end)); def age: (now - instant) | floor;'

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

if [[ -n "$grappe" ]]; then grappes=$grappe
else
    lire_aws reponse ecs list-clusters
    grappes=$(jq -r '.clusterArns[]?' <<< "$reponse") || lecture_ratee
fi
[[ -z "$grappes" ]] && { signaler $UNKNOWN "aucune grappe dans cette région"; conclure ""; }
suivis=0; voulues_total=0; actives_total=0; nb_grappes=0
while read -r arn; do
    nb_grappes=$((nb_grappes + 1))
    lire_aws reponse ecs list-services --cluster "$arn"
    # describe-services accepte dix services à la fois
    lots=$(jq -r '[.serviceArns[]?] | range(0; length; 10) as $i | .[$i:$i + 10] | join(" ")' <<< "$reponse") || lecture_ratee
    [[ -z "$lots" ]] && continue
    lire_aws_lot ecs describe-services --cluster "$arn" --services <<< "$lots"
    while IFS="$SEP" read -r nom voulues actives deploiement age; do
        [[ -z "$nom" ]] && continue
        [[ -n "$exclusion" && "${arn##*/}/${nom}" =~ $exclusion ]] && continue
        suivis=$((suivis + 1)); voulues_total=$((voulues_total + voulues)); actives_total=$((actives_total + actives))
        bloque=0
        [[ "$deploiement" == "FAILED" ]] && signaler $CRITICAL "${arn##*/}/${nom} : déploiement échoué"
        if [[ "$deploiement" == "IN_PROGRESS" ]] && (( age > ${blocage%.*} * 60 )); then bloque=1; signaler $WARNING "${arn##*/}/${nom} : déploiement en cours depuis $(duree "$age")"; fi
        if (( voulues > 0 && actives == 0 )); then signaler $CRITICAL "${arn##*/}/${nom} : aucune tâche en marche sur ${voulues}"
        elif (( actives < voulues )) && [[ "$deploiement" != "IN_PROGRESS" || $bloque -eq 1 ]]; then signaler $WARNING "${arn##*/}/${nom} : ${actives} tâche(s) en marche sur ${voulues}"; fi
    done < <(cat "${dossier}"/lot.* | jq -r "$DATES"'.services[]? | select(.status == "ACTIVE") | (([.deployments[]? | select(.status == "PRIMARY")] | first) // {}) as $d | [.serviceName, .desiredCount, .runningCount, ($d.rolloutState // ""), (if $d.createdAt then ($d.createdAt | age) else 0 end)] | map(tostring) | join("\u001f")')
    wait $! || lecture_ratee
done <<< "$grappes"
(( suivis == 0 )) && signaler $UNKNOWN "aucun service dans ${nb_grappes} grappe(s)"
mesure services "$suivis"
mesure taches_en_marche "$actives_total"
mesure taches_voulues "$voulues_total"
conclure "${nb_grappes} grappe(s), ${suivis} service(s), ${actives_total} tâche(s) en marche sur ${voulues_total}"
