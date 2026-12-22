#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bibliotheques_obsoletes.sh
# Description : Liste les services qui utilisent encore une bibliothèque
#               remplacée par une mise à jour, et restent donc vulnérables
#               jusqu'à leur redémarrage
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_bibliotheques_obsoletes.sh [-w <n>] [-c <n>]
#               [-E <valeur>] [-s <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# OpenSSL est corrigé, le paquet est à jour, et le serveur web continue de
# tourner avec l'ancienne version chargée en mémoire depuis trois mois. La
# sonde lit les fichiers réellement chargés par chaque processus : ni
# needrestart ni zypper ps ne sont nécessaires.
#
# check_reboot_requis.sh couvre le noyau ; celle-ci dit quoi redémarrer sans
# arrêter la machine.
#
# Droits : root, donc sudo dans la commande NRPE ; sinon seuls les processus du
# compte sont examinés
#
# Contrôles :
#   - services dont un processus utilise une bibliothèque ou un exécutable
#     supprimé du disque ≥ -w / -c (défaut 1 / aucun)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Bibliothèques sensibles seulement :
#   ./check_bibliotheques_obsoletes.sh -s 'libssl|libcrypto|libc[.]so|libgnutls' -c 1
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_bibliotheques_obsoletes]=/usr/bin/sudo /usr/lib/nagios/plugins/check_bibliotheques_obsoletes.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=1
seuil_critical=""
exclusion="^(user@[0-9]+|session-.*|init)"
seulement=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Services concernés avant WARNING (défaut 1)
  -c  Services concernés avant CRITICAL (facultatif)
  -E  Expression régulière des services à ignorer (défaut : sessions des
      utilisateurs)
  -s  Ne retenir que ces bibliothèques, par exemple
      'libssl|libcrypto|libc[.]so'
AIDE
}

while getopts "w:c:E:s:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        s) seulement="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Bibliothèques obsolètes"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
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

exiger_root
services=(); declare -A vus=()
examines=0
for chemin in /proc/[0-9]*; do
    [[ -r "${chemin}/maps" ]] || continue
    examines=$((examines + 1))
    # Exécutable ou bibliothèque chargés, puis supprimés du disque ; les fichiers
    # temporaires et la mémoire partagée supprimés sont normaux
    perdue=$(awk '$2 ~ /x/ && /\(deleted\)$/ && $6 ~ /^\/(usr|lib|lib64|bin|sbin|opt)\// { print $6; exit }' "${chemin}/maps" 2>/dev/null)
    [[ -z "$perdue" ]] && continue
    if [[ -n "$seulement" ]]; then perdue=$(awk -v m="$seulement" '$2 ~ /x/ && /\(deleted\)$/ && $6 ~ m { print $6; exit }' "${chemin}/maps" 2>/dev/null); [[ -z "$perdue" ]] && continue; fi
    unite=$(sed -nE 's#^0::.*/([^/]+)\.(service|scope)(/.*)?$#\1#p' "${chemin}/cgroup" 2>/dev/null)
    unite=${unite:-$(cat "${chemin}/comm" 2>/dev/null)}
    [[ -n "$exclusion" && "$unite" =~ $exclusion ]] && continue
    # Dans un conteneur, c'est l'image qu'il faut refaire : autre sujet, autre sonde
    [[ "$(readlink "${chemin}/ns/mnt" 2>/dev/null)" != "$(readlink /proc/1/ns/mnt)" && "$(cat "${chemin}/cgroup")" =~ (docker|libpod|kubepods|lxc) ]] && continue
    [[ -n "${vus[$unite]:-}" ]] && continue
    vus[$unite]=1; services+=("${unite} (${perdue##*/})")
done
(( examines == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun processus lisible"; exit $UNKNOWN; }
nombre=${#services[@]}
liste=$(printf '%s\n' "${services[@]}" | sort | head -8 | paste -sd, | sed 's/,/, /g'); (( nombre > 8 )) && liste+=" et $((nombre - 8)) autre(s)"
comparer "$nombre" "$seuil_warning" "$seuil_critical" "${nombre} service(s) à redémarrer : ${liste}"
mesure services_a_redemarrer "$nombre" "" "$seuil_warning" "$seuil_critical"
mesure processus_examines "$examines"
conclure "${examines} processus examinés, aucun ne garde une bibliothèque remplacée"
