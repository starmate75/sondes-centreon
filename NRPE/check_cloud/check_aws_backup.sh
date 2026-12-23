#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_aws_backup.sh
# Description : Surveille AWS Backup : travaux échoués ou expirés et ressources
#               dont la dernière sauvegarde est trop ancienne
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_aws_backup.sh [-r <valeur>] [-P <valeur>] [-w <n>]
#               [-c <n>] [-j <n>] [-o <n>] [-E <valeur>] [-t <n>] [-C <valeur>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une ressource supprimée reste dans la liste d'AWS Backup tant que ses points
# de restauration existent : au-delà de -o jours sans sauvegarde, elle n'alerte
# plus.
#
# Actions IAM à autoriser : backup:ListBackupJobs,
# backup:ListProtectedResources.
#
# Contrôles :
#   - Travail échoué, interrompu ou expiré, sauf si la même ressource a été
#     sauvegardée depuis → CRITICAL
#   - Travail partiel → WARNING
#   - Dernière sauvegarde de chaque ressource protégée
#   - Aucune ressource protégée → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/aws_credentials.conf ;
# facultatif) :
#   AWS_ACCESS_KEY_ID="AKIAIOSFODNN7EXAMPLE"
#   AWS_SECRET_ACCESS_KEY="xxxxxxxxxxxx"
#   AWS_DEFAULT_REGION="eu-west-3"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Sauvegardes hebdomadaires :
#   ./check_aws_backup.sh -r eu-west-3 -w 170 -c 340 -j 168
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_aws_backup.sh -r $ARG1$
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
age_warn=26
age_crit=50
periode=24
oubli=30
exclusion=""
delai=10
fichier_creds="/etc/centreon/aws_credentials.conf"
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -r  Région (défaut : celle du fichier d'identifiants ou du profil)
  -P  Profil du client aws, à la place du fichier d'identifiants
  -w  Âge de la dernière sauvegarde en heures, WARNING (défaut 26)
  -c  Âge de la dernière sauvegarde en heures, CRITICAL (défaut 50)
  -j  Travaux des dernières heures à contrôler (défaut 24)
  -o  Jours au-delà desquels une ressource est tenue pour retirée (défaut 30)
  -E  Expression régulière des ressources à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
  -C  Fichier d'identifiants (défaut /etc/centreon/aws_credentials.conf)
AIDE
}

while getopts "r:P:w:c:j:o:E:t:C:h" opt; do
    case $opt in
        r) region="$OPTARG" ;;
        P) profil="$OPTARG" ;;
        w) age_warn="$OPTARG" ;;
        c) age_crit="$OPTARG" ;;
        j) periode="$OPTARG" ;;
        o) oubli="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in age_warn age_crit periode oubli delai; do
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

prefixe="AWS Backup"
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

lire_aws travaux backup list-backup-jobs --by-created-after "$(date -u -d "-${periode%.*} hours" +%Y-%m-%dT%H:%M:%SZ)"
nb_travaux=0; nb_echecs=0
while IFS="$SEP" read -r nom statut motif; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    nb_travaux=$((nb_travaux + 1))
    case $statut in
        FAILED|ABORTED|EXPIRED) nb_echecs=$((nb_echecs + 1)); signaler $CRITICAL "${nom} : sauvegarde ${statut}${motif:+ (${motif:0:90})}" ;;
        PARTIAL) signaler $WARNING "${nom} : sauvegarde partielle" ;;
    esac
done < <(jq -r '[.BackupJobs[]? | select(.IsParent != true)] | group_by(.ResourceArn)[] | sort_by(.CreationDate) | . as $t
    | ([.[] | select(.State == "COMPLETED" or .State == "RUNNING" or .State == "CREATED" or .State == "PENDING" or .State == "FAILED" or .State == "ABORTED" or .State == "EXPIRED" or .State == "PARTIAL")] | last) // empty
    | [.ResourceName // (.ResourceArn | split(":") | last), .State, ((.StatusMessage // "") | gsub("[\n\r]"; " "))] | join("\u001f")' <<< "$travaux")
wait $! || lecture_ratee

lire_aws protegees backup list-protected-resources
suivies=0; plus_ancienne=0
while IFS="$SEP" read -r nom genre age; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    (( age > ${oubli%.*} * 86400 )) && continue
    suivies=$((suivies + 1))
    (( age > plus_ancienne )) && plus_ancienne=$age
    comparer "$((age / 3600))" "$age_warn" "$age_crit" "${nom} (${genre}) : dernière sauvegarde il y a $((age / 3600)) h"
done < <(jq -r "$DATES"'.Results[]? | select(.LastBackupTime) | [.ResourceName // (.ResourceArn | split(":") | last), .ResourceType, (.LastBackupTime | age | tostring)] | join("\u001f")' <<< "$protegees")
wait $! || lecture_ratee
(( suivies + nb_travaux == 0 )) && signaler $UNKNOWN "aucune ressource protégée dans cette région"
mesure ressources "$suivies"
mesure travaux_en_echec "$nb_echecs"
mesure sauvegarde_la_plus_ancienne "$((plus_ancienne / 3600))" "" "$age_warn" "$age_crit"
conclure "${suivies} ressource(s) sauvegardée(s), ${nb_travaux} travail(aux) en ${periode%.*} h, dernière sauvegarde la plus ancienne : $(duree "$plus_ancienne")"
