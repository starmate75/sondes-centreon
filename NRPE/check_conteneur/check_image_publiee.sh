#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_image_publiee.sh
# Description : Vérifie qu'une image de conteneur est toujours téléchargeable
#               depuis son registre, pour les architectures voulues, et signale
#               un changement d'empreinte
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_image_publiee.sh <image> [-p <n>] [-a <valeur>]
#               [-e <valeur>] [-i] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une image supprimée du registre ne se remarque qu'au pire moment : quand un
# nœud neuf doit la télécharger. Les registres publics font aussi disparaître
# les étiquettes anciennes, et les dépôts abandonnés.
#
# Le contrôle ne lit que le manifeste, par la même négociation de jeton qu'un
# docker pull ; rien n'est téléchargé. Sur Docker Hub, une lecture de manifeste
# avec -a compte dans le quota de téléchargement.
#
# Contrôles :
#   - image ou étiquette introuvable → CRITICAL ; registre injoignable →
#     CRITICAL
#   - architecture exigée absente → CRITICAL
#   - empreinte différente de -e → CRITICAL
#   - accès refusé → UNKNOWN (les registres publics répondent aussi ainsi pour
#     un dépôt disparu)
#
# Fichier d'identifiants (-C, défaut /etc/centreon/registre_credentials.conf ;
# facultatif) :
#   REGISTRE_COMPTE="supervision"
#   REGISTRE_MOT_DE_PASSE="motdepasse"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_image_publiee.sh nginx:1.29
#
#   Deux architectures exigées :
#   ./check_image_publiee.sh ghcr.io/exemple/outil:2.1 -a linux/amd64,linux/arm64
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_image_publiee.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
port=443
architectures=""
empreinte=""
http=0
fichier_creds="/etc/centreon/registre_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <image> [options]

  <image>  Référence complète de l'image, « registre/dépôt:étiquette » (premier
        argument ; docker.io par défaut)
  -p  Port (défaut 443)
  -a  Architectures exigées, séparées par des virgules (exemple :
      linux/amd64,linux/arm64)
  -e  Empreinte attendue (sha256:…) : une image republiée sous la même
      étiquette alerte
  -i  Registre en HTTP simple
  -C  Fichier d'identifiants (défaut /etc/centreon/registre_credentials.conf)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:a:e:iC:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        a) architectures="$OPTARG" ;;
        e) empreinte="$OPTARG" ;;
        i) http=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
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

prefixe="Image ${hote}"
etat=$OK
problemes=()
perfdata=""

# Ajoute un en-tête HTTP à la configuration curl : le secret n'apparaît jamais
# dans la liste des processus
entete_curl() {
    local texte=${1//\\/\\\\}
    printf 'header = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
}

# Ajoute un compte et son mot de passe à la configuration curl : le secret
# n'apparaît jamais dans la liste des processus
compte_curl() {
    local texte="$1:$2"
    texte=${texte//\\/\\\\}
    printf 'user = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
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

reference=$hote
[[ "${reference%%/*}" =~ [.:] || "${reference%%/*}" == "localhost" ]] && [[ "$reference" == */* ]] || reference="docker.io/${reference}"
registre=${reference%%/*}; depot=${reference#*/}
etiquette="latest"
if [[ "$depot" == *@* ]]; then etiquette=${depot#*@}; depot=${depot%%@*}; depot=${depot%%:*}
elif [[ "$depot" == *:* ]]; then etiquette=${depot##*:}; depot=${depot%:*}; fi
serveur=$registre
if [[ "$registre" == "docker.io" ]]; then
    serveur="registry-1.docker.io"
    [[ "$depot" == */* ]] || depot="library/${depot}"
fi
[[ "$serveur" == *:* || "$port" == "443" ]] || serveur+=":${port}"
schema="https"
(( http == 1 )) && schema="http"
adresse="${schema}://${serveur}/v2/${depot}/manifests/${etiquette}"
config_curl=$(mktemp) && entetes=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl" "$entetes"' EXIT

# Lit le manifeste ; code HTTP dans « code », corps dans « manifeste »
lire_manifeste() {
    manifeste=$(curl -s -S -L --max-time "$delai" --config "$config_curl" -D "$entetes" -w '\n%{http_code}' \
        -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' "$adresse" 2>&1) \
        || { echo "CRITICAL - ${prefixe} : registre ${registre} injoignable ($(sed 's/^curl: ([0-9]*) //' <<< "$manifeste" | head -1 | cut -c1-120))"; exit $CRITICAL; }
    code=${manifeste##*$'\n'}; manifeste=${manifeste%$'\n'*}
}
lire_manifeste
if [[ "$code" == "401" ]]; then
    defi=$(tr -d '\r' < "$entetes" | grep -i '^www-authenticate:' | tail -1)
    [[ -n "${REGISTRE_COMPTE:-}" ]] && compte_curl "$REGISTRE_COMPTE" "${REGISTRE_MOT_DE_PASSE:-}"
    if grep -qi 'bearer' <<< "$defi"; then
        royaume=$(sed -n 's/.*realm="\([^"]*\)".*/\1/p' <<< "$defi"); service=$(sed -n 's/.*service="\([^"]*\)".*/\1/p' <<< "$defi")
        jeton=$(curl -s --max-time "$delai" --config "$config_curl" -G --data-urlencode "service=${service}" --data-urlencode "scope=repository:${depot}:pull" "$royaume" 2>/dev/null | jq -r '.token // .access_token // empty' 2>/dev/null)
        [[ -z "$jeton" ]] && { echo "UNKNOWN - ${prefixe} : jeton refusé par ${registre}, dépôt disparu ou identifiants à vérifier"; exit $UNKNOWN; }
        : > "$config_curl"
        entete_curl "Authorization: Bearer ${jeton}"
    fi
    lire_manifeste
fi
case $code in
    200) ;;
    401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code}), dépôt disparu ou identifiants à vérifier"; exit $UNKNOWN ;;
    404) echo "CRITICAL - ${prefixe} : étiquette introuvable dans ${registre}"; exit $CRITICAL ;;
    429) echo "UNKNOWN - ${prefixe} : quota de lecture du registre épuisé"; exit $UNKNOWN ;;
    *) echo "CRITICAL - ${prefixe} : HTTP ${code} de ${registre}"; exit $CRITICAL ;;
esac
publiee=$(tr -d '\r' < "$entetes" | sed -n 's/^docker-content-digest: *//Ip' | tail -1)
publiee=${publiee:-sha256:$(printf '%s' "$manifeste" | sha256sum | cut -d' ' -f1)}
[[ -n "$empreinte" && "$empreinte" != "$publiee" ]] && signaler $CRITICAL "empreinte changée : ${publiee:0:19}… au lieu de ${empreinte:0:19}…"
disponibles=$(jq -r '[.manifests[]?.platform | select(. != null and .os != "unknown") | .os + "/" + .architecture + (if .variant then "/" + .variant else "" end)] | unique | join(",")' <<< "$manifeste" 2>/dev/null)
if [[ -n "$architectures" ]]; then
    if [[ -z "$disponibles" ]]; then signaler $UNKNOWN "image à architecture unique, non déclarée dans son manifeste"
    else
        IFS=',' read -r -a liste <<< "${architectures// /}"
        for voulue in "${liste[@]}"; do
            [[ ",${disponibles}," == *",${voulue},"* || ",${disponibles}," == *",${voulue}/"* ]] || signaler $CRITICAL "architecture ${voulue} absente"
        done
    fi
fi
conclure "téléchargeable, empreinte ${publiee:0:19}…${disponibles:+, architectures ${disponibles}}"
