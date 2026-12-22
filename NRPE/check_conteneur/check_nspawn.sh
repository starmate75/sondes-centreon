#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nspawn.sh
# Description : Surveille les conteneurs systemd-nspawn d'un hôte : conteneur
#               activé au démarrage mais arrêté ou en échec, et système invité
#               dégradé
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_nspawn.sh [-e <valeur>] [-E <valeur>] [-i] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# machinectl list ne montre que les conteneurs en marche : celui qui n'a pas
# redémarré n'y figure simplement plus. La sonde part donc des unités
# systemd-nspawn@ activées.
#
# Contrôles :
#   - conteneur activé au démarrage, ou exigé par -e, arrêté ou en échec →
#     CRITICAL
#   - avec -i, système invité dégradé (unité en échec à l'intérieur) → WARNING
#   - aucun conteneur activé ni en marche → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Avec l'état des systèmes invités :
#   ./check_nspawn.sh -i
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_nspawn]=/usr/lib/nagios/plugins/check_nspawn.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

exiges=""
exclusion=""
interieur=0
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -e  Conteneurs qui doivent tourner, séparés par des virgules (en plus de ceux
      activés au démarrage)
  -E  Expression régulière des conteneurs à ignorer
  -i  Vérifier aussi l'état de systemd dans chaque conteneur (root exigé)
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

while getopts "e:E:it:h" opt; do
    case $opt in
        e) exiges="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        i) interieur=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in machinectl systemctl timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="systemd-nspawn"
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

en_marche=$(timeout "$delai" machinectl list --no-legend --no-pager 2>/dev/null | awk '$2 == "container" { print $1 }')
# systemctl list-unit-files ne montre que le modèle : les instances activées se lisent dans les liens
actives=$(find /etc/systemd/system /run/systemd/system -path '*.wants/*' -name 'systemd-nspawn@?*.service' -printf '%f\n' 2>/dev/null | sed 's/^systemd-nspawn@\(.*\)\.service$/\1/')
total=0; presents=0
while read -r nom; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    unite="systemd-nspawn@${nom}.service"
    if ! grep -qxF -- "$nom" <<< "$en_marche"; then
        resultat=$(systemctl show "$unite" -p Result --value 2>/dev/null)
        signaler $CRITICAL "${nom} arrêté alors qu'il doit tourner$([[ -n "$resultat" && "$resultat" != "success" ]] && echo " (${resultat})")"; continue
    fi
    presents=$((presents + 1))
    if (( interieur == 1 )); then
        sante=$(timeout "$delai" systemctl --machine "$nom" is-system-running 2>&1 | tail -1)
        case $sante in
            running|starting|initializing) ;;
            degraded) signaler $WARNING "${nom} dégradé : $(timeout "$delai" systemctl --machine "$nom" --failed --no-legend --plain 2>/dev/null | awk '{ print $1 }' | head -3 | tr '\n' ' ')" ;;
            *) signaler $UNKNOWN "${nom} : état intérieur illisible (${sante:0:80})" ;;
        esac
    fi
done < <({ printf '%s\n' "$actives"; tr ',' '\n' <<< "$exiges"; } | sort -u)
while read -r nom; do
    [[ -z "$nom" ]] && continue
    grep -qxF -- "$nom" <<< "$actives" && continue
    [[ ",${exiges}," == *",${nom},"* ]] && continue
    total=$((total + 1)); presents=$((presents + 1))
done <<< "$en_marche"
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun conteneur activé ni en marche"; exit $UNKNOWN; }
mesure conteneurs "$total"
mesure conteneurs_en_marche "$presents"
conclure "${presents} conteneur(s) en marche sur ${total}"
