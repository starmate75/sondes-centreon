#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_maj_conteneur.sh
# Description : Signale qu'une mise à jour est disponible pour l'image d'un
#               conteneur, par comparaison de digests avec le registre amont
#               ou, pour une image construite localement, par comparaison du
#               commit de build avec la branche amont du dépôt GitHub
# Date        : 2026-12-23
# Version     : 1.4
# Usage       : ./check_maj_conteneur.sh -n <conteneur> [-m auto|registre|git]
#               [-d <owner/repo>] [-b <branche>] [-r <clone>] [-w <n>] [-c <n>]
#               [-s warning|critical] [-T <fichier_token>] [-t <timeout>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   check_update_docker.sh mesure l'ancienneté de l'image locale : il dit qu'une
#   image est vieille, jamais qu'une version plus récente existe. Une image
#   stable depuis six mois y ressort en anomalie, une image d'hier corrigeant
#   une CVE publiée ce matin y ressort en OK.
#
#   Ici la référence est l'amont, pas l'horloge. Deux amonts possibles :
#
#   • registre — l'image est pullée : le digest du manifest publié pour le tag
#     est comparé au digest de l'image que le conteneur exécute réellement.
#   • git — l'image est construite localement (cas du serveur MCP Centreon, qui
#     n'est publié sur aucun registre) : aucun registre ne répondra jamais, la
#     seule référence est le dépôt source. Le commit de build est comparé au
#     HEAD de la branche amont, et le retard est compté en commits.
#
#   En mode git, le commit de build est lu dans le label OCI
#   org.opencontainers.image.revision de l'image. À défaut, il est lu dans le
#   clone local (-r), ce qui suppose que le clone n'a pas avancé depuis le
#   build. Pour supprimer cette hypothèse, construire avec :
#     docker build --label org.opencontainers.image.revision=$(git rev-parse HEAD) .
#
#   Le poller doit joindre le registre et api.github.com. L'API GitHub anonyme
#   est limitée à 60 requêtes par heure et par IP : au-delà d'une poignée de
#   services en mode git, fournir un jeton avec -T.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Image pullée depuis Docker Hub :
#   ./check_maj_conteneur.sh -n watchtower
#
#   Image construite localement depuis un dépôt GitHub :
#   ./check_maj_conteneur.sh -n server -m git -d centreon/centreon-mcp \
#       -r /home/centreon/centreon-mcp -w 10 -c 50
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_maj_conteneur.sh -n $_SERVICECONTAINER$$ -m $_SERVICEMODE$$ -d $_SERVICEDEPOT$$ -r $_SERVICECLONE$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_maj_conteneur]=sudo /usr/lib/nagios/plugins/check_maj_conteneur.sh -n $ARG1$ -m $ARG2$ -d $ARG3$ -r $ARG4$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_maj_conteneur -a $_SERVICECONTAINER$$ $_SERVICEMODE$$ $_SERVICEDEPOT$$ $_SERVICECLONE$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   check_maj_conteneur : sudo /usr/lib/nagios/plugins/check_maj_conteneur.sh -n $ARG1$ -m $ARG2$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')

conteneur=""
mode="auto"
depot=""
branche=""
clone=""
fichier_token=""
seuil_warning=1
seuil_critical=""
severite="warning"
timeout=15

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    echo "Usage : $(basename "$0") -n <conteneur> [options]"
    echo ""
    echo "  -n  Nom du conteneur Docker (obligatoire)"
    echo "  -m  Mode : auto (défaut) | registre | git"
    echo "  -d  Dépôt GitHub owner/repo (mode git)"
    echo "  -b  Branche amont (mode git, défaut : branche par défaut du dépôt)"
    echo "  -r  Chemin du clone local (mode git, si l'image n'a pas de label OCI)"
    echo "  -w  Seuil WARNING en commits de retard (mode git, défaut: 1)"
    echo "  -c  Seuil CRITICAL en commits de retard (mode git, défaut: désactivé)"
    echo "  -s  Sévérité si mise à jour disponible en mode registre : warning (défaut) | critical"
    echo "  -T  Fichier contenant un jeton GitHub (évite la limite de 60 requêtes/h)"
    echo "  -t  Timeout réseau en secondes (défaut: 15)"
    echo "  -h  Afficher cette aide"
    exit $OK
}

while getopts "n:m:d:b:r:w:c:s:T:t:h" opt; do
    case $opt in
        n) conteneur="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        d) depot="$OPTARG" ;;
        b) branche="$OPTARG" ;;
        r) clone="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        s) severite="$OPTARG" ;;
        T) fichier_token="$OPTARG" ;;
        t) timeout="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$conteneur" ]] && { echo "UNKNOWN - Nom du conteneur manquant (-n)"; exit $UNKNOWN; }
[[ "$mode" =~ ^(auto|registre|git)$ ]] || { echo "UNKNOWN - Mode invalide : $mode"; exit $UNKNOWN; }
[[ "$severite" =~ ^(warning|critical)$ ]] || { echo "UNKNOWN - Sévérité invalide : $severite"; exit $UNKNOWN; }

command -v docker >/dev/null 2>&1 || { echo "UNKNOWN - Commande docker introuvable"; exit $UNKNOWN; }
command -v curl   >/dev/null 2>&1 || { echo "UNKNOWN - Commande curl introuvable";   exit $UNKNOWN; }

code_sortie_maj() {
    [[ "$severite" == "critical" ]] && echo "$CRITICAL" || echo "$WARNING"
}

# Découpe une référence d'image en registre, dépôt et tag (variables globales)
analyser_reference() {
    local reference="$1" premiere reste

    ref_tag="latest"
    reste="$reference"
    if [[ "${reference##*:}" != "$reference" && "${reference##*:}" != *"/"* ]]; then
        ref_tag="${reference##*:}"
        reste="${reference%:*}"
    fi

    premiere="${reste%%/*}"
    if [[ "$reste" == *"/"* && ( "$premiere" == *"."* || "$premiere" == *":"* || "$premiere" == "localhost" ) ]]; then
        ref_registre="$premiere"
        ref_depot="${reste#*/}"
    else
        ref_registre="registry-1.docker.io"
        ref_depot="$reste"
        [[ "$ref_depot" == *"/"* ]] || ref_depot="library/$ref_depot"
    fi
}

# Interroge le manifest d'un tag et renvoie son digest, en négociant le jeton
# d'accès anonyme annoncé par le registre dans son en-tête WWW-Authenticate
digest_amont() {
    local registre="$1" depot_image="$2" tag="$3"
    local accept entetes defi realm service scope jeton
    accept="application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json"

    entetes=$(curl -sI --max-time "$timeout" -H "Accept: $accept" \
        "https://${registre}/v2/${depot_image}/manifests/${tag}" 2>/dev/null) || return 1

    if grep -qi '^HTTP/[0-9.]* 401' <<< "$entetes"; then
        defi=$(grep -i '^www-authenticate:' <<< "$entetes" | head -1)
        realm=$(sed -nE 's/.*realm="([^"]+)".*/\1/p'     <<< "$defi")
        service=$(sed -nE 's/.*service="([^"]+)".*/\1/p' <<< "$defi")
        scope=$(sed -nE 's/.*scope="([^"]+)".*/\1/p'     <<< "$defi")
        [[ -z "$scope" ]] && scope="repository:${depot_image}:pull"
        [[ -z "$realm" ]] && return 1

        jeton=$(curl -s --max-time "$timeout" --get \
            --data-urlencode "service=${service}" \
            --data-urlencode "scope=${scope}" "$realm" 2>/dev/null \
            | sed -nE 's/.*"(token|access_token)":"([^"]+)".*/\2/p' | head -1)
        [[ -z "$jeton" ]] && return 1

        entetes=$(curl -sI --max-time "$timeout" -H "Accept: $accept" \
            --config <(option_curl header "Authorization: Bearer $jeton") \
            "https://${registre}/v2/${depot_image}/manifests/${tag}" 2>/dev/null) || return 1
    fi

    grep -qi '^HTTP/[0-9.]* 200' <<< "$entetes" || return 1
    grep -i '^docker-content-digest:' <<< "$entetes" | head -1 | tr -d '\r' | awk '{print $2}'
}

# Appelle l'API GitHub, avec jeton si un fichier en fournit un
appel_github() {
    local chemin="$1" jeton=""
    [[ -n "$fichier_token" && -r "$fichier_token" ]] && jeton=$(head -1 "$fichier_token" | tr -d '\r\n')
    if [[ -n "$jeton" ]]; then
        curl -s --max-time "$timeout" --config <(option_curl header "Authorization: Bearer $jeton") \
            -H "Accept: application/vnd.github+json" "https://api.github.com/${chemin}" 2>/dev/null
    else
        curl -s --max-time "$timeout" -H "Accept: application/vnd.github+json" \
            "https://api.github.com/${chemin}" 2>/dev/null
    fi
}

# ── Lecture de l'état local ────────────────────────────────────────────────
etat=$(timeout 15 docker inspect --format '{{.State.Status}}' "$conteneur" 2>/dev/null) \
    || { echo "UNKNOWN - Conteneur $conteneur introuvable (droits docker ?)"; exit $UNKNOWN; }

reference=$(timeout 15 docker inspect --format '{{.Config.Image}}' "$conteneur" 2>/dev/null)
id_image=$(timeout 15 docker inspect --format '{{.Image}}' "$conteneur" 2>/dev/null)
digest_local=$(timeout 15 docker image inspect "$id_image" --format '{{if .RepoDigests}}{{index .RepoDigests 0}}{{end}}' 2>/dev/null)
digest_local="${digest_local##*@}"
revision=$(timeout 15 docker image inspect "$id_image" \
    --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' 2>/dev/null)
[[ "$revision" == "<no value>" ]] && revision=""

[[ -z "$reference" ]] && { echo "UNKNOWN - Référence d'image illisible pour $conteneur"; exit $UNKNOWN; }
analyser_reference "$reference"

# ── Mode registre ──────────────────────────────────────────────────────────
if [[ "$mode" == "registre" || "$mode" == "auto" ]]; then
    distant=$(digest_amont "$ref_registre" "$ref_depot" "$ref_tag")

    if [[ -n "$distant" && -n "$digest_local" ]]; then
        if [[ "$distant" == "$digest_local" ]]; then
            echo "OK - $conteneur : image ${ref_depot}:${ref_tag} à jour (${digest_local:0:19}…), état $etat | 'maj_disponible'=0;;;0;1"
            exit $OK
        fi
        echo "$( [[ "$severite" == "critical" ]] && echo CRITICAL || echo WARNING ) - $conteneur : mise à jour disponible pour ${ref_depot}:${ref_tag} (locale ${digest_local:0:19}… → amont ${distant:0:19}…) | 'maj_disponible'=1;;;0;1"
        exit "$(code_sortie_maj)"
    fi

    if [[ "$mode" == "registre" ]]; then
        echo "UNKNOWN - $conteneur : manifest amont injoignable pour ${ref_registre}/${ref_depot}:${ref_tag} (image non publiée, réseau ou droits)"
        exit $UNKNOWN
    fi
fi

# ── Mode git ───────────────────────────────────────────────────────────────
if [[ -z "$depot" ]]; then
    echo "UNKNOWN - $conteneur : image ${ref_depot}:${ref_tag} absente du registre, dépôt GitHub à préciser (-d owner/repo)"
    exit $UNKNOWN
fi

sha_local="$revision"
origine="label OCI"
if [[ -z "$sha_local" && -n "$clone" ]]; then
    # safe.directory : le clone n'appartient pas à l'utilisateur qui exécute la
    # sonde, et git refuse alors de lire le dépôt (« propriétaire douteux »)
    sha_local=$(git -c safe.directory="$clone" -C "$clone" rev-parse HEAD 2>/dev/null)
    origine="clone $clone"
fi
[[ -z "$sha_local" ]] && { echo "UNKNOWN - $conteneur : commit de build inconnu (ni label OCI, ni clone lisible via -r)"; exit $UNKNOWN; }

if [[ -z "$branche" ]]; then
    branche=$(appel_github "repos/${depot}" | sed -nE 's/.*"default_branch": *"([^"]+)".*/\1/p' | head -1)
    [[ -z "$branche" ]] && { echo "UNKNOWN - $conteneur : dépôt ${depot} injoignable ou quota API GitHub atteint"; exit $UNKNOWN; }
fi

comparaison=$(appel_github "repos/${depot}/compare/${sha_local}...${branche}")
retard=$(sed -nE 's/.*"ahead_by": *([0-9]+).*/\1/p' <<< "$comparaison" | head -1)
# Le SHA du HEAD amont n'est pas un champ de premier niveau : il est lisible
# dans permalink_url, qui porte les deux extrémités de la comparaison
sha_amont=$(sed -nE 's|.*"permalink_url": *"[^"]*/compare/[^:]*:[0-9a-f]+\.\.\.[^:]*:([0-9a-f]+)".*|\1|p' <<< "$comparaison" | head -1)
[[ -z "$sha_amont" ]] && sha_amont="inconnu"
[[ -z "$retard" ]] && { echo "UNKNOWN - $conteneur : comparaison ${depot}@${branche} impossible (commit inconnu en amont ou quota API GitHub atteint)"; exit $UNKNOWN; }

perfdata="'maj_disponible'=$( [[ "$retard" -gt 0 ]] && echo 1 || echo 0 );;;0;1 'commits_retard'=${retard};${seuil_warning};${seuil_critical};0"
resume="$conteneur : ${retard} commit(s) de retard sur ${depot}@${branche} (build ${sha_local:0:7} d'après $origine → amont ${sha_amont:0:7})"

if [[ -n "$seuil_critical" && "$retard" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - $resume | $perfdata"
    exit $CRITICAL
elif [[ "$retard" -ge "$seuil_warning" ]]; then
    echo "WARNING - $resume | $perfdata"
    exit $WARNING
else
    echo "OK - $conteneur : image construite depuis ${depot}@${branche} à jour (${sha_local:0:7}), état $etat | $perfdata"
    exit $OK
fi
