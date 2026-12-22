#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_s3_verrouillage.sh
# Description : Vérifie qu'un seau S3 de sauvegardes ne peut pas être effacé
#               par un attaquant : verrouillage d'objets, durée de rétention et
#               versions
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_s3_verrouillage.sh [-u <valeur>] [-b <valeur>]
#               [-r <valeur>] [-j <n>] [-M] [-t <n>] [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un rançongiciel commence par les sauvegardes. Si la clé qui les écrit peut
# aussi les effacer, elles partent en premier. Le verrouillage d'objets en mode
# COMPLIANCE l'interdit à tout le monde, propriétaire du compte compris,
# pendant la durée fixée.
#
# Fonctionne avec AWS, MinIO, Scaleway, OVHcloud, Wasabi et Backblaze B2.
#
# Contrôles :
#   - verrouillage d'objets absent, ou sans règle par défaut → CRITICAL
#   - mode GOVERNANCE → WARNING, sauf avec -M
#   - rétention inférieure à -j jours (défaut 14) → CRITICAL
#   - versions suspendues → CRITICAL
#
# Fichier d'identifiants (-C, défaut
# /etc/centreon/s3_verrouillage_credentials.conf) :
# Compte limité à s3:GetBucketObjectLockConfiguration et s3:GetBucketVersioning
# :
#   S3_CLE="identifiant de la clé d'accès"
#   S3_SECRET="clé secrète"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Seau chez un hébergeur français :
#   ./check_s3_verrouillage.sh -u https://s3.fr-par.scw.cloud -b sauvegardes-exemple -r fr-par -j 30
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_s3_verrouillage]=/usr/lib/nagios/plugins/check_s3_verrouillage.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

url=""
seau=""
region="us-east-1"
jours=14
gouvernance_ok=0
delai=15
fichier_creds="/etc/centreon/s3_verrouillage_credentials.conf"
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse du service S3, par exemple https://s3.eu-west-3.amazonaws.com
      (obligatoire)
  -b  Nom du seau (obligatoire)
  -r  Région (défaut us-east-1)
  -j  Rétention minimale exigée, en jours (défaut 14)
  -M  Accepter le mode GOVERNANCE, qu'un compte privilégié peut lever
  -t  Délai maximum par requête en secondes (défaut 15)
  -C  Fichier d'identifiants (défaut
      /etc/centreon/s3_verrouillage_credentials.conf)
AIDE
}

while getopts "u:b:r:j:Mt:C:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        b) seau="$OPTARG" ;;
        r) region="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        M) gouvernance_ok=1 ;;
        t) delai="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in jours delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl xmllint; do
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
for variable in S3_CLE S3_SECRET; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

prefixe="Verrou S3"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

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

[[ -n "$url" && -n "$seau" ]] || { echo "UNKNOWN - ${prefixe} : préciser l'adresse et le seau avec -u et -b"; exit $UNKNOWN; }
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
printf 'user = "%s:%s"\n' "$S3_CLE" "$S3_SECRET" > "$config_curl"
# Requête signée ; la réponse va dans « reponse », le code HTTP dans « code »
demander() {
    local brut
    brut=$(curl -sS --max-time "$delai" --config "$config_curl" --aws-sigv4 "aws:amz:${region}:s3" -w '\n%{http_code}' "${url%/}/${seau}?$1=" 2>&1) || { echo "UNKNOWN - ${prefixe} ${seau} : ${brut%%$'\n'*}"; exit $UNKNOWN; }
    code=${brut##*$'\n'}; reponse=${brut%$'\n'*}
}
extraire() { xmllint --xpath "string(//*[local-name()=\"$1\"])" - <<< "$reponse" 2>/dev/null; }
refuser() { echo "UNKNOWN - ${prefixe} ${seau} : $(extraire Code) (code HTTP ${code})"; exit $UNKNOWN; }
demander versioning; [[ "$code" == "200" ]] || refuser
versions=$(extraire Status); [[ "$versions" == "Enabled" ]] || signaler $CRITICAL "versions $([[ "$versions" == "Suspended" ]] && echo suspendues || echo "jamais activées") : un objet réécrit est perdu"
demander object-lock; duree_verrou=0; mode=""
if [[ "$code" == "404" && "$(extraire Code)" == ObjectLock* ]]; then signaler $CRITICAL "aucun verrouillage d'objets : tout peut être effacé"
elif [[ "$code" != "200" ]]; then refuser
else
    mode=$(extraire Mode); nj=$(extraire Days); na=$(extraire Years); duree_verrou=$(( ${nj:-0} + ${na:-0} * 365 ))
    if [[ -z "$mode" ]]; then signaler $CRITICAL "verrouillage activé, mais sans règle par défaut : les objets n'ont aucune protection s'ils ne la demandent pas"
    else
        [[ "$mode" == "GOVERNANCE" && "$gouvernance_ok" == "0" ]] && signaler $WARNING "mode GOVERNANCE : un compte privilégié peut lever la protection"
        LC_ALL=C awk -v a="$duree_verrou" -v b="$jours" 'BEGIN { exit !(a < b) }' && signaler $CRITICAL "rétention de ${duree_verrou} j pour ${jours} exigés"
    fi
fi
mesure retention "$duree_verrou" "j" "" "${jours}:"
conclure "${seau} verrouillé ${duree_verrou} j en mode ${mode}, versions actives"
