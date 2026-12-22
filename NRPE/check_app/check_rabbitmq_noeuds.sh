#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rabbitmq_noeuds.sh
# Description : Contrôle les nœuds d'une grappe RabbitMQ : nœud arrêté, alarme
#               de mémoire ou de disque, coupure réseau entre nœuds,
#               descripteurs et processus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_rabbitmq_noeuds.sh <ip> [-p <n>] [-S] [-k] [-n <n>]
#               [-w <n>] [-c <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand un seul nœud atteint sa limite de mémoire ou de disque, RabbitMQ bloque
# tous les producteurs de la grappe. Les connexions restent ouvertes et les
# consommateurs travaillent encore : côté application, les envois restent
# simplement suspendus, sans erreur.
#
# Contrôles :
#   - nœud arrêté, ou moins de -n nœuds en marche → CRITICAL
#   - alarme de mémoire ou de disque → CRITICAL (tous les producteurs sont
#     bloqués)
#   - coupure réseau entre nœuds (partition) → CRITICAL
#   - mémoire, descripteurs ou processus Erlang ≥ -w / -c % de leur limite
#     (défaut 80 / 95)
#   - nœud en maintenance (drain) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/rabbitmq_credentials.conf) :
# Compte avec l'étiquette monitoring :
#   RABBITMQ_USER="..."
#   RABBITMQ_PASSWORD="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_rabbitmq_noeuds.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_rabbitmq_noeuds.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=15672
https=0
insecure=0
minimum=1
taux_warning=80
taux_critical=95
fichier_creds="/etc/centreon/rabbitmq_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur RabbitMQ (premier argument)
  -p  Port (défaut 15672)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -n  Nombre minimal de nœuds en marche (défaut 1)
  -w  Occupation d'une limite (mémoire, descripteurs, processus) avant WARNING,
      en % (défaut 80)
  -c  Occupation d'une limite avant CRITICAL, en % (défaut 95)
  -C  Fichier d'identifiants (défaut /etc/centreon/rabbitmq_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skn:w:c:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        n) minimum="$OPTARG" ;;
        w) taux_warning="$OPTARG" ;;
        c) taux_critical="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port minimum taux_warning taux_critical delai; do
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
for variable in RABBITMQ_USER RABBITMQ_PASSWORD; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="RabbitMQ nœuds ${hote}"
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

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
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

compte_curl "$RABBITMQ_USER" "$RABBITMQ_PASSWORD"

appel_json "/api/nodes" reponse
total=0; en_marche=0; pire=0
while IFS="$SEP" read -r nom marche alarme_memoire alarme_disque vidage coupures memoire descripteurs processus; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    if [[ "$marche" != "true" ]]; then signaler $CRITICAL "nœud ${nom} arrêté"; continue; fi
    en_marche=$((en_marche + 1))
    [[ "$alarme_memoire" == "true" ]] && signaler $CRITICAL "${nom} : alarme de mémoire, producteurs bloqués"
    [[ "$alarme_disque" == "true" ]] && signaler $CRITICAL "${nom} : alarme de disque, producteurs bloqués"
    [[ "$vidage" == "true" ]] && signaler $WARNING "${nom} en maintenance"
    [[ -n "$coupures" ]] && signaler $CRITICAL "${nom} ne voit plus ${coupures}"
    for couple in "mémoire|${memoire}" "descripteurs de fichiers|${descripteurs}" "processus Erlang|${processus}"; do
        taux=${couple#*|}
        [[ -z "$taux" ]] && continue
        (( taux > pire )) && pire=$taux
        comparer "$taux" "$taux_warning" "$taux_critical" "${nom} : ${couple%%|*} à ${taux} % de la limite"
    done
done < <(jq -r 'def taux(u; m): if (m // 0) > 0 then ((u // 0) * 100 / m | floor) else "" end;
    .[] | [.name, .running, .mem_alarm // false, .disk_free_alarm // false, .being_drained // false, (.partitions // [] | join(", ")),
    taux(.mem_used; .mem_limit), taux(.fd_used; .fd_total), taux(.proc_used; .proc_total)] | map(tostring) | join("\u001f")' <<< "$reponse")
(( en_marche < ${minimum%.*} )) && signaler $CRITICAL "${en_marche} nœud(s) en marche, ${minimum} attendu(s) au moins"
mesure noeuds "$en_marche"
mesure limite_la_plus_occupee "$pire" % "$taux_warning" "$taux_critical"
conclure "${en_marche}/${total} nœud(s) en marche, aucune alarme, limite la plus occupée à ${pire} %"
