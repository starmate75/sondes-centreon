#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_containerd.sh
# Description : Vérifie le moteur containerd : réponse du démon, greffons en
#               erreur et tâches arrêtées, dans tous ses espaces de noms
#               (Kubernetes, Docker, nerdctl)
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_containerd.sh [-a <valeur>] [-g <valeur>] [-E <valeur>]
#               [-w <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand le greffon CRI ne se charge pas (erreur dans config.toml, limite de
# fichiers ouverts), containerd démarre quand même et systemd l'affiche actif.
# Kubernetes, lui, ne peut plus rien lancer sur le nœud : « unknown service
# runtime.v1.RuntimeService ».
#
# Socket réservée à root : exécuter par sudo.
#
# Contrôles :
#   - démon muet ou arrêté → CRITICAL
#   - greffon indispensable (-g) en erreur, écarté ou absent → CRITICAL ; autre
#     greffon en erreur → WARNING
#   - réponse plus lente que -w secondes (défaut 5) → WARNING
#   - tâches arrêtées mais jamais nettoyées : comptées
#   - hôte Docker seul : le greffon CRI y est désactivé d'origine, utiliser -g
#     overlayfs
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Nœud K3s :
#   ./check_containerd.sh -a /run/k3s/containerd/containerd.sock
#
#   Hôte Docker :
#   ./check_containerd.sh -g overlayfs
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_containerd]=/usr/lib/nagios/plugins/check_containerd.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

adresse="/run/containerd/containerd.sock"
greffons="cri,overlayfs"
exclusion=""
lenteur=5
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -a  Socket de containerd (défaut /run/containerd/containerd.sock ; K3s :
      /run/k3s/containerd/containerd.sock)
  -g  Greffons indispensables, séparés par des virgules (défaut cri,overlayfs)
  -E  Expression régulière des greffons à ignorer
  -w  Temps de réponse avant WARNING, en secondes (défaut 5)
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

while getopts "a:g:E:w:t:h" opt; do
    case $opt in
        a) adresse="$OPTARG" ;;
        g) greffons="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) lenteur="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in lenteur delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in ctr timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="containerd"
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

[[ -S "$adresse" ]] || { [[ -x "$(dirname "$adresse")" ]] || { echo "UNKNOWN - ${prefixe} : $(dirname "$adresse") absent ou illisible par $(id -un)"; exit $UNKNOWN; }; echo "CRITICAL - ${prefixe} : socket ${adresse} absente, démon arrêté"; exit $CRITICAL; }
[[ -w "$adresse" ]] || { echo "UNKNOWN - ${prefixe} : ${adresse} refusée à $(id -un), exécuter par sudo"; exit $UNKNOWN; }

# Interroge containerd ; conclut elle-même en cas d'échec
interroger() {
    local contenu_lu
    contenu_lu=$(timeout "$delai" ctr --address "$adresse" "${@:2}" 2>&1) || { echo "CRITICAL - ${prefixe} : démon muet ($(tail -1 <<< "$contenu_lu" | tr '|' '/' | cut -c1-140))"; exit $CRITICAL; }
    printf -v "$1" '%s' "$contenu_lu"
}
debut=$(date +%s%N)
interroger version version
ecoule=$((($(date +%s%N) - debut) / 1000000))
version=$(awk '/^Server:/ { s = 1 } s && $1 == "Version:" { print $2; exit }' <<< "$version")
interroger liste_greffons plugins ls
charges=0; vus=" "
while read -r type nom reste; do
    [[ -z "$nom" || "$type" == "TYPE" ]] && continue
    statut=${reste##* }
    [[ "$statut" == "ok" ]] && { charges=$((charges + 1)); vus+="${nom} "; continue; }
    [[ ",${greffons}," == *",${nom},"* ]] && continue
    [[ -n "$exclusion" && "${type}.${nom}" =~ $exclusion ]] && continue
    [[ "$statut" == "error" ]] && signaler $WARNING "greffon ${type##*.containerd.}.${nom} en erreur"
done <<< "$liste_greffons"
IFS=',' read -r -a liste <<< "$greffons"
for nom in "${liste[@]}"; do
    [[ "$vus" == *" ${nom} "* ]] || signaler $CRITICAL "greffon indispensable ${nom} pas chargé"
done
interroger espaces namespaces ls -q
taches=0; arretees=0; nombre_espaces=0
while read -r espace; do
    [[ -z "$espace" ]] && continue
    nombre_espaces=$((nombre_espaces + 1))
    interroger liste_taches --namespace "$espace" tasks ls
    taches=$((taches + $(grep -c ' RUNNING' <<< "$liste_taches")))
    arretees=$((arretees + $(grep -c ' STOPPED' <<< "$liste_taches")))
done <<< "$espaces"
comparer "$(LC_ALL=C awk -v m="$ecoule" 'BEGIN { printf "%.2f", m / 1000 }')" "$lenteur" "" "réponse en ${ecoule} ms"
mesure temps_reponse "$ecoule" "ms"
mesure greffons_charges "$charges"
mesure taches_en_marche "$taches"
mesure taches_arretees "$arretees"
conclure "version ${version}, ${charges} greffon(s) chargé(s), ${taches} tâche(s) en marche dans ${nombre_espaces} espace(s) de noms"
