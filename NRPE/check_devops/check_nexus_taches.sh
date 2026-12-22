#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nexus_taches.sh
# Description : Contrôle les tâches planifiées d'un Sonatype Nexus 3
#               (compactage, nettoyage, sauvegarde) : dernière exécution en
#               échec ou jamais faite
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_nexus_taches.sh <ip> [-p <n>] [-S] [-k] [-x <valeur>]
#               [-e <valeur>] [-j <n>] [-b <valeur>] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Supprimer des composants dans Nexus ne libère rien tant que la tâche «
# Compact blob store » n'est pas passée ; elle n'existe pas à l'installation.
# La sonde signale les tâches qui échouent et, avec -e, celles qui manquent.
#
# Contrôles :
#   - dernière exécution FAILED → CRITICAL ; CANCELED ou INTERRUPTED → WARNING
#   - type exigé (-e) absent ou désactivé → WARNING ; exécution plus vieille
#     que -j jours → WARNING
#   - tâches désactivées ignorées
#
# Fichier d'identifiants (-C, défaut /etc/centreon/nexus_credentials.conf) :
# Droit nx-tasks-read :
#   NEXUS_USER="..."
#   NEXUS_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_nexus_taches.sh 192.0.2.10
#
#   Exiger un compactage par semaine :
#   ./check_nexus_taches.sh 192.0.2.10 -e blobstore.compact -j 8
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_nexus_taches.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8081
https=0
insecure=0
exclusion=""
exigees=""
jours=0
chemin=""
fichier_creds="/etc/centreon/nexus_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Nexus tâches (premier argument)
  -p  Port (défaut 8081)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -x  Expression régulière des tâches à ignorer, sur leur nom ou leur type
  -e  Types de tâches qui doivent exister, séparés par des virgules (exemple :
      blobstore.compact)
  -j  Âge maximal de la dernière exécution d'une tâche exigée, en jours (défaut
      0 : pas de contrôle)
  -b  Préfixe d'URL de Nexus, par exemple /nexus (vide par défaut)
  -C  Fichier d'identifiants (défaut /etc/centreon/nexus_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skx:e:j:b:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        x) exclusion="$OPTARG" ;;
        e) exigees="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        b) chemin="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port jours delai; do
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
for variable in NEXUS_USER NEXUS_PASS; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Nexus tâches ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
perfdata=""

# Ajoute un compte et son mot de passe à la configuration curl : le secret
# n'apparaît jamais dans la liste des processus
compte_curl() {
    local texte="$1:$2"
    texte=${texte//\\/\\\\}
    printf 'user = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
}

# Interroge une route et range le corps dans la variable nommée $2 ; code HTTP
# dans code_http. Appelée hors sous-shell pour que ses exit terminent la sonde.
# $3 : codes HTTP tolérés en plus de 200 ; ensuite : arguments curl
appel() {
    local contenu_appel retour_appel reste_appel=$((BUDGET - SECONDS))
    (( reste_appel < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    (( reste_appel > delai )) && reste_appel=$delai
    contenu_appel=$(curl -s -S --max-time "$reste_appel" "${options_curl[@]}" -w '\n%{http_code}' "${@:4}" "${base_url}$1" 2>&1)
    retour_appel=$?
    if (( retour_appel != 0 )); then
        echo "CRITICAL - ${prefixe} : injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $CRITICAL
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), identifiants à vérifier"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, port, chemin ou version à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $CRITICAL ;;
    esac
}

# Comme appel, mais exige une réponse JSON
appel_json() {
    appel "$@"
    jq -e 'type' <<< "${!2}" >/dev/null 2>&1 && return 0
    echo "UNKNOWN - ${prefixe} : réponse illisible sur ${1%%\?*} (JSON attendu)"
    exit $UNKNOWN
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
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

compte_curl "$NEXUS_USER" "$NEXUS_PASS"

base_url+="${chemin%/}"
maintenant=$(date +%s)
taches="[]"; suite=""
while :; do
    appel_json "/service/rest/v1/tasks${suite:+?continuationToken=${suite}}" lot
    taches=$(jq -c -s '.[0] + .[1].items' <<< "${taches}${lot}")
    suite=$(jq -r '.continuationToken // empty' <<< "$lot")
    [[ -z "$suite" ]] && break
done
total=0; en_echec=0
while IFS="$SEP" read -r nom type resultat quand; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" ]] && [[ "$nom" =~ $exclusion || "$type" =~ $exclusion ]] && continue
    total=$((total + 1))
    case $resultat in
        FAILED*) en_echec=$((en_echec + 1)); signaler $CRITICAL "${nom} en échec le ${quand:0:16}" ;;
        CANCELED*|INTERRUPTED*) en_echec=$((en_echec + 1)); signaler $WARNING "${nom} interrompue le ${quand:0:16}" ;;
    esac
done < <(jq -r '.[] | select(.enabled != false) | [.name, .type, .lastRunResult // "", .lastRun // ""] | join("\u001f")' <<< "$taches")
IFS=',' read -r -a types <<< "$exigees"
for type in "${types[@]}"; do
    dernier=$(jq -r --arg t "$type" '[.[] | select(.type == $t and .enabled != false)] | if length == 0 then "absente" else (map(.lastRun // "") | max | if . == "" then "jamais" else . end) end' <<< "$taches")
    case $dernier in
        absente) signaler $WARNING "aucune tâche ${type} active" ;;
        jamais) (( ${jours%.*} > 0 )) && signaler $WARNING "tâche ${type} jamais exécutée" ;;
        *) age=$((maintenant - $(date -d "$dernier" +%s)))
           (( ${jours%.*} > 0 && age > ${jours%.*} * 86400 )) && signaler $WARNING "tâche ${type} pas exécutée depuis $(duree "$age")" ;;
    esac
done
mesure taches "$total"
mesure taches_en_echec "$en_echec" "" 1
conclure "${total} tâche(s) active(s), aucune en échec"
