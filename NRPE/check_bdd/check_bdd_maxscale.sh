#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_maxscale.sh
# Description : Supervise un proxy MariaDB MaxScale par son API REST : état
#               des serveurs (Master, Slave, Down, Maintenance), présence
#               d'un primaire, état des moniteurs et des services
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_maxscale.sh <ip> [-p <port>] [-S] [-k]
#               [-C <credentials>] [-n <serveurs>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Contrôles :
#   - serveur Down (injoignable ou refusé par le moniteur) → CRITICAL
#   - aucun serveur Master alors qu'un moniteur mariadbmon
#     ou galeramon les surveille                       → CRITICAL
#   - serveur en Maintenance ou Draining               → WARNING
#   - moniteur arrêté                                  → CRITICAL
#     (plus de bascule automatique, état des serveurs figé)
#   - service arrêté                                   → CRITICAL
#   - moins de serveurs Running que -n                 → CRITICAL (défaut 0 = pas de contrôle)
# Le serveur Master est nommé dans la sortie, pour suivre les bascules
# dans l'historique du service.
#
# L'API écoute en 8989, uniquement en local par défaut (admin_host) ;
# compte en lecture seule conseillé (maxctrl create user supervision ...
# --type=basic).
#
# Fichier d'identifiants (-C, défaut /etc/centreon/maxscale_credentials.conf) :
#   MAXSCALE_USER="supervision"
#   MAXSCALE_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   MaxScale local, trois serveurs :
#   ./check_bdd_maxscale.sh 127.0.0.1 -n 3
#
#   API en HTTPS :
#   ./check_bdd_maxscale.sh 10.32.72.103 -S -k
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_maxscale.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=8989
https=0
insecure=0
fichier_creds="/etc/centreon/maxscale_credentials.conf"
creds_explicite=0
serveurs_attendus=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse de MaxScale (premier argument)
  -p  Port de l'API REST (défaut 8989)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -C  Fichier d'identifiants MAXSCALE_USER / MAXSCALE_PASS (défaut /etc/centreon/maxscale_credentials.conf)
  -n  Nombre minimal de serveurs Running (défaut : pas de contrôle)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:SkC:n:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        n) serveurs_attendus="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done
if [[ -r "$fichier_creds" ]]; then
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif [[ -e "$fichier_creds" ]]; then
    echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"; exit $UNKNOWN
fi
[[ -z "${MAXSCALE_USER:-}" ]] && { echo "UNKNOWN - Identifiants MaxScale absents (MAXSCALE_USER / MAXSCALE_PASS dans ${fichier_creds})"; exit $UNKNOWN; }

# Identifiants passés par un fichier de configuration curl, jamais en argument
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
chmod 600 "$config_curl"
printf 'user = "%s:%s"\n' "${MAXSCALE_USER//\"/\\\"}" "${MAXSCALE_PASS//\"/\\\"}" > "$config_curl"
options_curl=(-s -S --max-time "$delai" --config "$config_curl" -w '\n%{http_code}')
(( insecure == 1 )) && options_curl+=(-k)
schema="http"
(( https == 1 )) && schema="https"
prefixe="MaxScale ${hote}:${port}"

# Interroge une ressource de l'API et range la réponse dans la variable
# nommée $2 ; appelée hors sous-shell pour que ses exit terminent la sonde
appel() {
    local reponse code
    reponse=$(curl "${options_curl[@]}" "${schema}://${hote}:${port}/v1/$1" 2>&1)
    code=$(tail -1 <<< "$reponse")
    reponse=$(sed '$d' <<< "$reponse")
    case $code in
        200) printf -v "$2" '%s' "$reponse" ;;
        000) echo "CRITICAL - ${prefixe} : API injoignable ($(head -1 <<< "$reponse" | sed 's/^curl: ([0-9]*) //' | cut -c1-120))"; exit $CRITICAL ;;
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé à l'API (HTTP ${code}), identifiants à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code} sur /v1/$1"; exit $CRITICAL ;;
    esac
}

appel servers serveurs
appel monitors moniteurs
appel services services

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

nb=0
en_service=0
maitres=()
while IFS=$'\x1f' read -r nom etat_serveur; do
    [[ -z "$nom" ]] && continue
    nb=$((nb + 1))
    [[ ",${etat_serveur// /}," == *",Running,"* ]] && en_service=$((en_service + 1))
    [[ "$etat_serveur" == *Master* ]] && maitres+=("$nom")
    # Un serveur en maintenance peut être arrêté volontairement : « Maintenance, Down »
    if [[ "$etat_serveur" != *Maintenance* ]] && [[ "$etat_serveur" == *Down* || "$etat_serveur" != *Running* ]]; then
        signaler $CRITICAL "serveur ${nom} hors service (${etat_serveur})"
    elif [[ "$etat_serveur" == *Maintenance* || "$etat_serveur" == *Draining* ]]; then
        signaler $WARNING "serveur ${nom} en ${etat_serveur}"
    fi
done < <(jq -r '.data[] | [.id, .attributes.state] | join("\u001f")' <<< "$serveurs")

replication=0
while IFS=$'\x1f' read -r nom module etat_moniteur; do
    [[ -z "$nom" ]] && continue
    [[ "$module" == "mariadbmon" || "$module" == "galeramon" ]] && replication=1
    [[ "$etat_moniteur" != "Running" ]] && signaler $CRITICAL "moniteur ${nom} (${module}) ${etat_moniteur}"
done < <(jq -r '.data[] | [.id, .attributes.module, .attributes.state] | join("\u001f")' <<< "$moniteurs")

while IFS=$'\x1f' read -r nom etat_service; do
    [[ -z "$nom" ]] && continue
    [[ "$etat_service" != "Started" ]] && signaler $CRITICAL "service ${nom} ${etat_service}"
done < <(jq -r '.data[] | [.id, (.attributes.state // "Started")] | join("\u001f")' <<< "$services")

(( replication == 1 && ${#maitres[@]} == 0 )) && signaler $CRITICAL "aucun serveur Master"
(( serveurs_attendus > 0 && en_service < serveurs_attendus )) && signaler $CRITICAL "${en_service} serveur(s) en service sur ${serveurs_attendus} attendus"

perfdata="'serveurs_en_service'=${en_service};;${serveurs_attendus}:;0;${nb}"
texte_ok="${en_service}/${nb} serveur(s) en service"
(( ${#maitres[@]} > 0 )) && texte_ok+=", Master ${maitres[*]}"

if (( etat != OK )); then
    etiquette="WARNING"
    (( etat == CRITICAL )) && etiquette="CRITICAL"
    (( etat == UNKNOWN )) && etiquette="UNKNOWN"
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "${etiquette} - ${prefixe} : ${detail% / } | ${perfdata}"
    exit $etat
fi
echo "OK - ${prefixe} : ${texte_ok} | ${perfdata}"
exit $OK
