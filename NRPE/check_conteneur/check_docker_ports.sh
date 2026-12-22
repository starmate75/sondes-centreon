#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_ports.sh
# Description : Contrôle les ports que les conteneurs Docker ouvrent sur toutes
#               les interfaces de l'hôte, en passant devant le pare-feu
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_docker_ports.sh [-a <valeur>] [-s <valeur>]
#               [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Docker écrit ses propres règles, évaluées avant celles d'UFW ou de firewalld
# : « -p 5432:5432 » ouvre la base à tout le réseau, même si le pare-feu de
# l'hôte annonce le port fermé. Le remède est de publier sur 127.0.0.1.
#
# Droits : groupe docker, ou exécution par sudo
#
# Contrôles :
#   - API Docker sans chiffrement (2375) ouverte → CRITICAL
#   - port sensible du conteneur publié sur toutes les interfaces → WARNING
#   - avec -a, tout port de l'hôte hors de la liste → WARNING
#   - publication sur une adresse précise de l'hôte : non signalée
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur web, rien d'autre n'est permis :
#   ./check_docker_ports.sh -a 80,443
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_docker_ports]=/usr/lib/nagios/plugins/check_docker_ports.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

autorises=""
sensibles="2375,2376,3306,5432,1433,1521,6379,11211,27017,9200,9300,5601,2379,8086,5672,9092,2181,5984,7000,9042"
exclusion=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -a  Ports autorisés sur toutes les interfaces, séparés par des virgules
      (défaut : seuls les ports sensibles alertent)
  -s  Ports sensibles, séparés par des virgules (défaut : bases de données,
      caches, files de messages, API Docker)
  -E  Expression régulière des conteneurs à ignorer
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "a:s:E:t:h" opt; do
    case $opt in
        a) autorises="$OPTARG" ;;
        s) sensibles="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in docker jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Ports Docker"
etat=$OK
problemes=()
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Interroge le démon Docker et range la réponse dans la variable nommée $1 ;
# ensuite : arguments de docker. Appelée hors sous-shell pour que ses exit
# terminent la sonde
lire_docker() {
    local contenu_lu retour_lu
    contenu_lu=$(timeout "$delai" docker "${@:2}" 2>&1)
    retour_lu=$?
    if (( retour_lu == 0 )); then
        printf -v "$1" '%s' "$contenu_lu"
        return 0
    fi
    (( retour_lu == 124 )) && { echo "CRITICAL - ${prefixe} : démon Docker sans réponse en ${delai} s"; exit $CRITICAL; }
    contenu_lu=$(tail -1 <<< "$contenu_lu" | tr '|' '/' | cut -c1-160)
    case $contenu_lu in
        *"permission denied"*) echo "UNKNOWN - ${prefixe} : $(id -un) n'a pas accès au démon Docker (groupe docker ou sudo)"; exit $UNKNOWN ;;
        *"annot connect"*|*"failed to connect"*) echo "CRITICAL - ${prefixe} : démon Docker arrêté ou injoignable"; exit $CRITICAL ;;
    esac
    echo "UNKNOWN - ${prefixe} : docker $2 a échoué (${contenu_lu})"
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

lire_docker identifiants ps -q --no-trunc
[[ -z "$identifiants" ]] && conclure "aucun conteneur en marche"
mapfile -t liste <<< "$identifiants"
lire_docker conteneurs inspect "${liste[@]}"
publies=0; ecarts=0
while IFS="$SEP" read -r nom interne externe; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    publies=$((publies + 1))
    [[ ",${autorises// /}," == *",${externe%/*},"* ]] && continue
    if [[ "$interne" == "2375/tcp" ]]; then ecarts=$((ecarts + 1)); signaler $CRITICAL "${nom} : API Docker sans chiffrement ouverte sur le port ${externe}"
    elif [[ ",${sensibles// /}," == *",${interne%/*},"* ]]; then ecarts=$((ecarts + 1)); signaler $WARNING "${nom} : port sensible ${interne} ouvert à tous sur ${externe}"
    elif [[ -n "$autorises" ]]; then ecarts=$((ecarts + 1)); signaler $WARNING "${nom} : port ${externe} non autorisé"; fi
done < <(jq -r '.[] | (.Name | ltrimstr("/")) as $nom | (.NetworkSettings.Ports // {}) | to_entries[] | (.key | split("/")) as $p
    | [.value[]? | select(.HostIp == "0.0.0.0" or .HostIp == "::" or .HostIp == "") | .HostPort] | unique[] as $h | [$nom, ($p | join("/")), ($h + "/" + $p[1])] | join("\u001f")' <<< "$conteneurs")
wait $! || lecture_ratee
mesure ports_ouverts "$publies"
mesure ports_en_ecart "$ecarts" "" 1
conclure "${publies} port(s) ouvert(s) sur toutes les interfaces, tous admis"
