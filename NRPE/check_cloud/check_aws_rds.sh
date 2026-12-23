#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_aws_rds.sh
# Description : Surveille les bases Amazon RDS et Aurora : état, espace libre,
#               processeur, retard de réplication et sauvegardes
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_aws_rds.sh [-r <valeur>] [-P <valeur>] [-w <n>]
#               [-c <n>] [-u <n>] [-U <n>] [-a <n>] [-A <n>] [-E <valeur>]
#               [-t <n>] [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Stockage plein, une base RDS passe en « storage-full » et refuse toute
# écriture. Le stockage d'Aurora grandit seul : il n'est pas mesuré.
#
# Actions IAM à autoriser : rds:DescribeDBInstances, cloudwatch:GetMetricData.
#
# Contrôles :
#   - Base en panne, inaccessible ou au stockage plein → CRITICAL ; en cours de
#     modification → signalée sans alerte
#   - Remplissage du stockage, processeur et retard des réplicas
#   - Sauvegardes automatiques coupées → WARNING
#   - Base joignable depuis Internet → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/aws_credentials.conf ;
# facultatif) :
#   AWS_ACCESS_KEY_ID="AKIAIOSFODNN7EXAMPLE"
#   AWS_SECRET_ACCESS_KEY="xxxxxxxxxxxx"
#   AWS_DEFAULT_REGION="eu-west-3"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Bases de production seulement :
#   ./check_aws_rds.sh -r eu-west-3 -E '^(dev|test)-'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_aws_rds.sh -r $ARG1$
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
disque_warn=80
disque_crit=90
cpu_warn=85
cpu_crit=95
retard_warn=60
retard_crit=600
exclusion=""
delai=10
fichier_creds="/etc/centreon/aws_credentials.conf"
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -r  Région (défaut : celle du fichier d'identifiants ou du profil)
  -P  Profil du client aws, à la place du fichier d'identifiants
  -w  Remplissage du stockage en %, WARNING (défaut 80)
  -c  Remplissage du stockage en %, CRITICAL (défaut 90)
  -u  Processeur en %, WARNING (défaut 85)
  -U  Processeur en %, CRITICAL (défaut 95)
  -a  Retard d'un réplica en secondes, WARNING (défaut 60)
  -A  Retard d'un réplica en secondes, CRITICAL (défaut 600)
  -E  Expression régulière des bases à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
  -C  Fichier d'identifiants (défaut /etc/centreon/aws_credentials.conf)
AIDE
}

while getopts "r:P:w:c:u:U:a:A:E:t:C:h" opt; do
    case $opt in
        r) region="$OPTARG" ;;
        P) profil="$OPTARG" ;;
        w) disque_warn="$OPTARG" ;;
        c) disque_crit="$OPTARG" ;;
        u) cpu_warn="$OPTARG" ;;
        U) cpu_crit="$OPTARG" ;;
        a) retard_warn="$OPTARG" ;;
        A) retard_crit="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in disque_warn disque_crit cpu_warn cpu_crit retard_warn retard_crit delai; do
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

prefixe="RDS"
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

lire_aws bases rds describe-db-instances
declare -A tailles=()
suivies=0; arretees=0; travaux=0
ressources=""
while IFS="$SEP" read -r nom statut moteur taille retention publique replica; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    suivies=$((suivies + 1))
    case $statut in
        available|storage-optimization|storage-config-upgrade) ;;
        stopped|stopping) arretees=$((arretees + 1)); continue ;;
        failed|storage-full|inaccessible-encryption-credentials*|incompatible-*|restore-error|insufficient-capacity) signaler $CRITICAL "${nom} : ${statut}" ;;
        *) travaux=$((travaux + 1)) ;;
    esac
    # Un réplica tient ses sauvegardes de sa source ; Aurora les garde toujours
    [[ "$retention" == "0" && "$replica" == "non" && "$moteur" != aurora* ]] && signaler $WARNING "${nom} : sauvegardes automatiques coupées"
    [[ "$publique" == "true" ]] && signaler $WARNING "${nom} : joignable depuis Internet"
    [[ "$moteur" != aurora* ]] && tailles["$nom"]=$taille
    ressources+="${nom}"$'\n'
done < <(jq -r '.DBInstances[]? | [.DBInstanceIdentifier, .DBInstanceStatus, .Engine, .AllocatedStorage, .BackupRetentionPeriod, .PubliclyAccessible, (if .ReadReplicaSourceDBInstanceIdentifier then "oui" else "non" end)] | map(tostring) | join("\u001f")' <<< "$bases")
wait $! || lecture_ratee
(( suivies == 0 )) && { signaler $UNKNOWN "aucune base dans cette région"; conclure ""; }

lire_mesures AWS/RDS DBInstanceIdentifier 20 300 FreeStorageSpace:Minimum CPUUtilization:Average ReplicaLag:Maximum AuroraReplicaLag:Maximum <<< "$ressources"
muettes=0
while read -r nom; do
    [[ -z "$nom" ]] && continue
    cpu=${mesures["${nom}/CPUUtilization"]:-}
    [[ -z "$cpu" ]] && muettes=$((muettes + 1))
    if [[ -n "$cpu" ]]; then
        comparer "$cpu" "$cpu_warn" "$cpu_crit" "${nom} : processeur à ${cpu} %"
        mesure "processeur_${nom}" "$cpu" % "$cpu_warn" "$cpu_crit"
    fi
    libre=${mesures["${nom}/FreeStorageSpace"]:-}
    if [[ -n "$libre" && "${tailles["$nom"]:-0}" != "0" ]]; then
        part=$(LC_ALL=C awk -v l="$libre" -v t="${tailles["$nom"]}" 'BEGIN { p = 100 - l * 100 / (t * 1073741824); printf "%.1f", (p < 0) ? 0 : p }')
        comparer "$part" "$disque_warn" "$disque_crit" "${nom} : stockage rempli à ${part} %"
        mesure "stockage_${nom}" "$part" % "$disque_warn" "$disque_crit"
    fi
    # Aurora compte en millisecondes, les autres moteurs en secondes ; -1 : réplication arrêtée
    retard=${mesures["${nom}/ReplicaLag"]:-}
    [[ -z "$retard" && -n "${mesures["${nom}/AuroraReplicaLag"]:-}" ]] && retard=$(LC_ALL=C awk -v m="${mesures["${nom}/AuroraReplicaLag"]}" 'BEGIN { printf "%.3f", m / 1000 }')
    if [[ "$retard" == -* ]]; then signaler $CRITICAL "${nom} : réplication arrêtée"
    elif [[ -n "$retard" ]]; then
        comparer "$retard" "$retard_warn" "$retard_crit" "${nom} : réplica en retard de ${retard} s"
        mesure "retard_${nom}" "$retard" s "$retard_warn" "$retard_crit"
    fi
done <<< "$ressources"
(( muettes > 0 )) && signaler $WARNING "${muettes} base(s) sans mesure CloudWatch depuis 20 min"
texte="${suivies} base(s) suivie(s)"
(( arretees > 0 )) && texte+=", ${arretees} arrêtée(s)"
(( travaux > 0 )) && texte+=", ${travaux} en cours de modification"
conclure "$texte"
