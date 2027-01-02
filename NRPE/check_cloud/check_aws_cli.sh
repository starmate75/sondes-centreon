#!/usr/bin/env bash
# =============================================================================
# NOM         : check_aws_cli.sh
# DESCRIPTION : Surveille des ressources AWS via le CLI aws
# USAGE       : check_aws_cli.sh -m <mode> [-r <region>] [-b <bucket>] [-w <warn>]
#               [-c <crit>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# CONFIGURATION : Credentials AWS
#
#   Option 1 - Fichier centreon (prioritaire) :
#   sudo bash -c 'cat > /etc/centreon/aws_credentials.conf << EOF
#   # Credentials AWS - créé le $(date +%Y-%m-%d)
#   export AWS_ACCESS_KEY_ID="AKIAIOSFODNN7EXAMPLE"
#   export AWS_SECRET_ACCESS_KEY="wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
#   export AWS_DEFAULT_REGION="eu-west-1"
#   EOF'
#   sudo chmod 640 /etc/centreon/aws_credentials.conf
#   sudo chown root:centreon /etc/centreon/aws_credentials.conf
#
#   Option 2 - Profil AWS standard : ~/.aws/credentials (déjà configuré)
#
# MODES disponibles :
#   instances : compte EC2 running/stopped/terminated
#   volumes   : volumes EBS non attachés (coût inutile)
#   s3        : taille d'un bucket S3 (nécessite -b <bucket>)
#   cloudwatch: latence ELB/ALB via CloudWatch (nécessite -b <alb_name>)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Compter les instances EC2 :
#   ./check_aws_cli.sh -m instances -r eu-west-1
#
#   Volumes EBS non attachés :
#   ./check_aws_cli.sh -m volumes -w 5 -c 20
#
#   Taille d'un bucket S3 :
#   ./check_aws_cli.sh -m s3 -b mon-bucket-backup -w 100 -c 500
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_aws_cli.sh -m $_SERVICEAWSMODE$ -r $_SERVICEAWSREGION$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_aws_cli]=/usr/lib/nagios/plugins/check_aws_cli.sh -m $ARG1$ -r $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_aws_cli -a $_SERVICEAWSMODE$ $_SERVICEAWSREGION$ $_SERVICEWARNING$ $_SERVICECRITICAL$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_aws_cli : /usr/lib/nagios/plugins/check_aws_cli.sh -m $ARG1$ -r $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   check_aws_cli!$_SERVICEAWSMODE$!$_SERVICEAWSREGION$!$_SERVICEWARNING$!$_SERVICECRITICAL$
#
# =============================================================================
# =============================================================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"
readonly VERSION="1.2"
readonly CREDENTIALS_FILE="/etc/centreon/aws_credentials.conf"

# Valeurs par défaut
MODE=""
REGION="eu-west-1"
BUCKET=""
WARN=10
CRIT=50
TIMEOUT=30

usage() {
    echo "Usage: ${PROGNAME} -m <mode> [-r <region>] [-b <bucket/nom>] [-w <warn>] [-c <crit>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -m  Mode : instances | volumes | s3 | cloudwatch"
    echo "  -r  Région AWS (défaut: ${REGION})"
    echo "  -b  Nom du bucket S3 ou ALB (selon mode)"
    echo "  -w  Seuil WARNING (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "m:r:b:w:c:t:h" opt; do
    case "${opt}" in
        m) MODE="${OPTARG}" ;;
        r) REGION="${OPTARG}" ;;
        b) BUCKET="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if [[ -z "${MODE}" ]]; then
    echo "UNKNOWN - Mode manquant (-m)"
    exit $UNKNOWN
fi

# Chargement credentials si fichier présent
if [[ -r "${CREDENTIALS_FILE}" ]]; then
    source "${CREDENTIALS_FILE}"
fi

if ! command -v aws &>/dev/null; then
    echo "UNKNOWN - Commande 'aws' introuvable (paquet awscli requis)"
    exit $UNKNOWN
fi

# Vérification connectivité AWS
if ! timeout "${TIMEOUT}" aws sts get-caller-identity --region "${REGION}" &>/dev/null; then
    echo "CRITICAL - Impossible de s'authentifier auprès d'AWS (région: ${REGION})"
    exit $CRITICAL
fi

# Un appel refusé ou interrompu n'est pas un compte nul
refus_api() {
    echo "UNKNOWN - Appel AWS sans réponse exploitable en ${REGION} (droit $1 manquant ou délai de ${TIMEOUT}s dépassé)"
    exit $UNKNOWN
}

# --- Mode : instances EC2 ---
if [[ "${MODE}" == "instances" ]]; then
    running=$(timeout "${TIMEOUT}" aws ec2 describe-instances \
        --region "${REGION}" \
        --filters "Name=instance-state-name,Values=running" \
        --query "length(Reservations[].Instances[])" \
        --output text 2>/dev/null) || running=""

    stopped=$(timeout "${TIMEOUT}" aws ec2 describe-instances \
        --region "${REGION}" \
        --filters "Name=instance-state-name,Values=stopped" \
        --query "length(Reservations[].Instances[])" \
        --output text 2>/dev/null) || stopped=""

    terminated=$(timeout "${TIMEOUT}" aws ec2 describe-instances \
        --region "${REGION}" \
        --filters "Name=instance-state-name,Values=terminated" \
        --query "length(Reservations[].Instances[])" \
        --output text 2>/dev/null) || terminated=""

    for nombre in "${running}" "${stopped}" "${terminated}"; do
        [[ "${nombre}" =~ ^[0-9]+$ ]] || refus_api "ec2:DescribeInstances"
    done

    perfdata="'instances_running'=${running} 'instances_stopped'=${stopped} 'instances_terminated'=${terminated}"
    echo "OK - EC2 (${REGION}) : ${running} actives, ${stopped} arrêtées, ${terminated} terminées | ${perfdata}"
    exit $OK
fi

# --- Mode : volumes EBS non attachés ---
if [[ "${MODE}" == "volumes" ]]; then
    volumes_libres=$(timeout "${TIMEOUT}" aws ec2 describe-volumes \
        --region "${REGION}" \
        --filters "Name=status,Values=available" \
        --query "length(Volumes[])" \
        --output text 2>/dev/null) || volumes_libres=""

    [[ "${volumes_libres}" =~ ^[0-9]+$ ]] || refus_api "ec2:DescribeVolumes"

    perfdata="'volumes_non_attaches'=${volumes_libres};${WARN};${CRIT};0;"

    if (( volumes_libres >= CRIT )); then
        echo "CRITICAL - ${volumes_libres} volume(s) EBS non attaché(s) en ${REGION} (coût inutile) | ${perfdata}"
        exit $CRITICAL
    elif (( volumes_libres >= WARN )); then
        echo "WARNING - ${volumes_libres} volume(s) EBS non attaché(s) en ${REGION} | ${perfdata}"
        exit $WARNING
    else
        echo "OK - ${volumes_libres} volume(s) EBS non attaché(s) en ${REGION} | ${perfdata}"
        exit $OK
    fi
fi

# --- Mode : taille bucket S3 ---
if [[ "${MODE}" == "s3" ]]; then
    if [[ -z "${BUCKET}" ]]; then
        echo "UNKNOWN - Nom du bucket manquant (-b) pour mode=s3"
        exit $UNKNOWN
    fi

    s3_output=$(timeout "${TIMEOUT}" aws s3 ls --recursive --summarize \
        "s3://${BUCKET}" 2>/dev/null) || {
        echo "CRITICAL - Impossible d'accéder au bucket S3 : ${BUCKET}"
        exit $CRITICAL
    }

    taille_octets=$(awk '/Total Size:/    {print $3; exit}' <<< "${s3_output}") || taille_octets=0
    nb_objets=$(awk     '/Total Objects:/ {print $3; exit}' <<< "${s3_output}") || nb_objets=0
    [[ "${taille_octets}" =~ ^[0-9]+$ ]] || refus_api "s3:ListBucket"
    taille_mb=$(( ${taille_octets:-0} / 1024 / 1024 ))

    perfdata="'taille_mb'=${taille_mb};${WARN};${CRIT};0; 'nb_objets'=${nb_objets:-0}"

    if (( taille_mb >= CRIT )); then
        echo "CRITICAL - Bucket ${BUCKET} : ${taille_mb}MB, ${nb_objets} objets | ${perfdata}"
        exit $CRITICAL
    elif (( taille_mb >= WARN )); then
        echo "WARNING - Bucket ${BUCKET} : ${taille_mb}MB, ${nb_objets} objets | ${perfdata}"
        exit $WARNING
    else
        echo "OK - Bucket ${BUCKET} : ${taille_mb}MB, ${nb_objets:-0} objets | ${perfdata}"
        exit $OK
    fi
fi

# --- Mode : CloudWatch (latence ALB) ---
if [[ "${MODE}" == "cloudwatch" ]]; then
    if [[ -z "${BUCKET}" ]]; then
        echo "UNKNOWN - Nom ALB manquant (-b) pour mode=cloudwatch"
        exit $UNKNOWN
    fi

    end_time=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    start_time=$(date -u -d "5 minutes ago" +%Y-%m-%dT%H:%M:%SZ)

    latence=$(timeout "${TIMEOUT}" aws cloudwatch get-metric-statistics \
        --region "${REGION}" \
        --namespace "AWS/ApplicationELB" \
        --metric-name "TargetResponseTime" \
        --dimensions "Name=LoadBalancer,Value=${BUCKET}" \
        --start-time "${start_time}" \
        --end-time "${end_time}" \
        --period 300 \
        --statistics Average \
        --query "Datapoints[0].Average" \
        --output text 2>/dev/null) || latence="echec"

    [[ "${latence}" == "echec" ]] && refus_api "cloudwatch:GetMetricStatistics"
    if [[ "${latence}" == "None" ]] || [[ -z "${latence}" ]]; then
        echo "OK - Aucune donnée CloudWatch pour ALB ${BUCKET} (pas de trafic ?) | 'latence_ms'=0;${WARN};${CRIT}"
        exit $OK
    fi

    latence_ms=$(echo "${latence}" | awk '{printf "%d", $1 * 1000}')
    perfdata="'latence_ms'=${latence_ms};${WARN};${CRIT};0;"

    if (( latence_ms >= CRIT )); then
        echo "CRITICAL - ALB ${BUCKET} : latence ${latence_ms}ms | ${perfdata}"
        exit $CRITICAL
    elif (( latence_ms >= WARN )); then
        echo "WARNING - ALB ${BUCKET} : latence ${latence_ms}ms | ${perfdata}"
        exit $WARNING
    else
        echo "OK - ALB ${BUCKET} : latence ${latence_ms}ms | ${perfdata}"
        exit $OK
    fi
fi

echo "UNKNOWN - Mode non reconnu : ${MODE} (valeurs valides : instances, volumes, s3, cloudwatch)"
exit $UNKNOWN
