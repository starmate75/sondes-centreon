#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_aws_iam.sh
# Description : Contrôle les accès d'un compte AWS : compte racine, double
#               authentification, clés d'accès anciennes ou inutilisées
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_aws_iam.sh [-r <valeur>] [-P <valeur>] [-w <n>]
#               [-c <n>] [-i <n>] [-E <valeur>] [-t <n>] [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le rapport d'identifiants est produit par AWS et gardé quatre heures : un
# contrôle toutes les six heures suffit.
#
# Actions IAM à autoriser : iam:GenerateCredentialReport,
# iam:GetCredentialReport (politique gérée IAMReadOnlyAccess, plus la
# génération).
#
# Contrôles :
#   - Compte racine sans double authentification, ou avec une clé d'accès →
#     CRITICAL
#   - Utilisateur à mot de passe sans double authentification → WARNING
#   - Clé d'accès active trop ancienne ou inutilisée
#
# Fichier d'identifiants (-C, défaut /etc/centreon/aws_credentials.conf ;
# facultatif) :
#   AWS_ACCESS_KEY_ID="AKIAIOSFODNN7EXAMPLE"
#   AWS_SECRET_ACCESS_KEY="xxxxxxxxxxxx"
#   AWS_DEFAULT_REGION="eu-west-3"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Compte de secours accepté sans double authentification :
#   ./check_aws_iam.sh -E '^secours$'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_aws_iam.sh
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
jours_warn=90
jours_crit=365
inactif=90
exclusion=""
delai=10
fichier_creds="/etc/centreon/aws_credentials.conf"
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -r  Région (défaut : celle du fichier d'identifiants ou du profil)
  -P  Profil du client aws, à la place du fichier d'identifiants
  -w  Âge d'une clé d'accès active en jours, WARNING (défaut 90)
  -c  Âge d'une clé d'accès active en jours, CRITICAL (défaut 365)
  -i  Jours sans usage au-delà desquels une clé active est signalée (défaut 90,
      vide : ne pas contrôler)
  -E  Expression régulière des utilisateurs à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
  -C  Fichier d'identifiants (défaut /etc/centreon/aws_credentials.conf)
AIDE
}

while getopts "r:P:w:c:i:E:t:C:h" opt; do
    case $opt in
        r) region="$OPTARG" ;;
        P) profil="$OPTARG" ;;
        w) jours_warn="$OPTARG" ;;
        c) jours_crit="$OPTARG" ;;
        i) inactif="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in jours_warn jours_crit inactif delai; do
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

prefixe="IAM"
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

# AWS produit le rapport en quelques secondes ; il est réutilisé pendant quatre heures
while :; do
    lire_aws demande iam generate-credential-report
    [[ "$(jq -r '.State // empty' <<< "$demande")" == "COMPLETE" ]] && break
    sleep 2
done
lire_aws rapport iam get-credential-report
lignes=$(jq -r '.Content' <<< "$rapport" | base64 -d 2>/dev/null)
[[ "$lignes" == user,arn,* ]] || lecture_ratee
utilisateurs=0; cles=0; plus_vieille=0; racine=0
maintenant=$(date +%s)
# Colonnes lues par leur nom : AWS en ajoute au fil des ans
while IFS="$SEP" read -r nom actif mfa cle1 date1 usage1 cle2 date2 usage2; do
    [[ -z "$nom" ]] && continue
    if [[ "$nom" == "<root_account>" ]]; then
        racine=1
        [[ "$mfa" == "true" ]] || signaler $CRITICAL "compte racine sans double authentification"
        [[ "$cle1" == "true" || "$cle2" == "true" ]] && signaler $CRITICAL "compte racine doté d'une clé d'accès"
        continue
    fi
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    utilisateurs=$((utilisateurs + 1))
    [[ "$actif" == "true" && "$mfa" != "true" ]] && signaler $WARNING "${nom} : mot de passe sans double authentification"
    for couple in "${cle1}${SEP}${date1}${SEP}${usage1}" "${cle2}${SEP}${date2}${SEP}${usage2}"; do
        IFS="$SEP" read -r active creation usage <<< "$couple"
        [[ "$active" == "true" ]] || continue
        cles=$((cles + 1))
        creation=$(date -d "$creation" +%s 2>/dev/null) || continue
        age=$(((maintenant - creation) / 86400))
        (( age > plus_vieille )) && plus_vieille=$age
        # Jamais utilisée : l'âge de la clé en tient lieu
        usage=$(date -d "$usage" +%s 2>/dev/null) || usage=$creation
        sans_usage=$(((maintenant - usage) / 86400))
        oubli=""
        [[ -n "$inactif" ]] && (( sans_usage > ${inactif%.*} )) && oubli="inutilisée depuis ${sans_usage} j"
        if [[ -n "$jours_warn" ]] && (( age > ${jours_warn%.*} )); then
            comparer "$age" "$jours_warn" "$jours_crit" "${nom} : clé d'accès de ${age} j${oubli:+, ${oubli}}"
        elif [[ -n "$oubli" ]]; then signaler $WARNING "${nom} : clé ${oubli}"; fi
    done
done < <(awk -F, -v OFS="$SEP" 'NR == 1 { for (i = 1; i <= NF; i++) c[$i] = i; next }
    { print $c["user"], $c["password_enabled"], $c["mfa_active"], $c["access_key_1_active"], $c["access_key_1_last_rotated"], $c["access_key_1_last_used_date"], $c["access_key_2_active"], $c["access_key_2_last_rotated"], $c["access_key_2_last_used_date"] }' <<< "$lignes")
(( racine == 0 )) && signaler $UNKNOWN "compte racine absent du rapport d'identifiants"
mesure utilisateurs "$utilisateurs"
mesure cles_actives "$cles"
mesure cle_la_plus_ancienne "$plus_vieille" "" "$jours_warn" "$jours_crit"
conclure "compte racine protégé, ${utilisateurs} utilisateur(s), ${cles} clé(s) active(s), la plus ancienne de ${plus_vieille} j"
