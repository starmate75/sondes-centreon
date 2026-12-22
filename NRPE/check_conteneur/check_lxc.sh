#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_lxc.sh
# Description : Surveille les conteneurs LXC classiques (lxc-start, sans Incus
#               ni LXD) : conteneur à démarrage automatique arrêté, figé ou
#               absent
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_lxc.sh [-P <valeur>] [-e <valeur>] [-E <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un conteneur marqué lxc.start.auto = 1 est censé tourner : arrêté, il est
# signalé sans qu'il soit besoin de le nommer. Pour Proxmox VE, voir les sondes
# dédiées.
#
# Les conteneurs du système ne sont visibles que de root : exécuter par sudo.
#
# Contrôles :
#   - conteneur à démarrage automatique, ou exigé par -e, arrêté → CRITICAL ;
#     exigé et absent → CRITICAL
#   - conteneur figé (FROZEN) → WARNING
#   - aucun conteneur visible → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Un conteneur vital :
#   ./check_lxc.sh -e dns
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_lxc]=/usr/lib/nagios/plugins/check_lxc.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

chemin=""
exiges=""
exclusion=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -P  Répertoire des conteneurs (défaut : celui de LXC, /var/lib/lxc)
  -e  Conteneurs qui doivent tourner, séparés par des virgules
  -E  Expression régulière des conteneurs à ignorer
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

while getopts "P:e:E:t:h" opt; do
    case $opt in
        P) chemin="$OPTARG" ;;
        e) exiges="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in lxc-ls timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="LXC"
etat=$OK
problemes=()
perfdata=""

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

options=()
[[ -n "$chemin" ]] && options+=(-P "$chemin")
donnees=$(timeout "$delai" lxc-ls "${options[@]}" -f -F NAME,STATE,AUTOSTART 2>&1) || { echo "UNKNOWN - ${prefixe} : liste illisible ($(tail -1 <<< "$donnees" | tr '|' '/' | cut -c1-140))"; exit $UNKNOWN; }
total=0; en_marche=0; presents=" "
while read -r nom statut auto; do
    [[ -z "$nom" || "$nom" == "NAME" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); presents+="${nom} "
    case $statut in
        RUNNING) en_marche=$((en_marche + 1)) ;;
        FROZEN) signaler $WARNING "${nom} figé" ;;
        *) [[ "$auto" == "1" || ",${exiges}," == *",${nom},"* ]] && signaler $CRITICAL "${nom} arrêté alors qu'il doit tourner (${statut})" ;;
    esac
done <<< "$donnees"
IFS=',' read -r -a liste <<< "$exiges"
for nom in "${liste[@]}"; do
    [[ "$presents" == *" ${nom} "* ]] || signaler $CRITICAL "${nom} absent"
done
(( total == 0 && etat == OK )) && { echo "UNKNOWN - ${prefixe} : aucun conteneur visible par $(id -un)"; exit $UNKNOWN; }
mesure conteneurs "$total"
mesure conteneurs_en_marche "$en_marche"
conclure "${total} conteneur(s) dont ${en_marche} en marche"
