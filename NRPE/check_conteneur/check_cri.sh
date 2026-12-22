#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cri.sh
# Description : Interroge le moteur de conteneurs d'un nœud Kubernetes par
#               l'interface CRI (containerd ou CRI-O), sans passer par l'API du
#               cluster : moteur prêt, réseau prêt, conteneurs qui plantent
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_cri.sh [-a <valeur>] [-r <n>] [-E <valeur>] [-s <n>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand l'API du cluster est tombée, c'est tout ce qui reste pour savoir ce que
# fait un nœud, y compris les pods du plan de contrôle eux-mêmes. Lancée par
# NRPE sur chaque nœud, la sonde ne dépend de rien d'autre.
#
# Socket réservée à root : exécuter par sudo.
#
# Contrôles :
#   - moteur injoignable, ou pas prêt (RuntimeReady) → CRITICAL
#   - réseau des pods pas prêt (NetworkReady) → CRITICAL
#   - conteneur arrêté en erreur après au moins -r redémarrages (défaut 5),
#     sans remplaçant en marche → WARNING
#   - images occupant au moins -s Go (défaut 100) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Nœud K3s :
#   ./check_cri.sh -a unix:///run/k3s/containerd/containerd.sock
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_cri]=/usr/lib/nagios/plugins/check_cri.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

adresse=""
relances=5
exclusion=""
taille_images=100
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -a  Socket du moteur (défaut : celle de /etc/crictl.yaml, sinon containerd
      puis CRI-O)
  -r  Redémarrages d'un conteneur avant WARNING, s'il est arrêté (défaut 5)
  -E  Expression régulière des conteneurs à ignorer, « espace/pod(conteneur) »
  -s  Espace occupé par les images avant WARNING, en Go (défaut 100)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "a:r:E:s:t:h" opt; do
    case $opt in
        a) adresse="$OPTARG" ;;
        r) relances="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        s) taille_images="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in relances taille_images delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in crictl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="CRI"
etat=$OK
problemes=()
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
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

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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
if [[ -z "$adresse" && ! -f /etc/crictl.yaml ]]; then
    for candidate in /run/containerd/containerd.sock /run/crio/crio.sock /run/k3s/containerd/containerd.sock; do
        [[ -S "$candidate" ]] && { adresse="unix://${candidate}"; break; }
    done
    [[ -z "$adresse" ]] && { echo "UNKNOWN - ${prefixe} : aucune socket de moteur trouvée ou visible par $(id -un)"; exit $UNKNOWN; }
fi
[[ -n "$adresse" ]] && options+=(--runtime-endpoint "unix://${adresse#unix://}" --image-endpoint "unix://${adresse#unix://}")

journal=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal"' EXIT

# Interroge le moteur ; conclut elle-même en cas d'échec
interroger() {
    local contenu_lu
    contenu_lu=$(timeout "$delai" crictl "${options[@]}" "${@:2}" 2>"$journal")
    if ! jq -e 'type == "object"' <<< "$contenu_lu" >/dev/null 2>&1; then
        contenu_lu=$(grep -v 'level=warn' "$journal" | tail -1 | sed 's/.*msg="//; s/\\"//g' | grep -oE '(rpc error|validate|unknown|connection).*' | sed 's/.*desc = //; s/"//g' | tr '|' '/' | cut -c1-160)
        grep -qi 'permission denied' <<< "$contenu_lu" && { echo "UNKNOWN - ${prefixe} : socket refusée à $(id -un), exécuter par sudo"; exit $UNKNOWN; }
        echo "CRITICAL - ${prefixe} : moteur muet (${contenu_lu:-délai de ${delai} s dépassé})"; exit $CRITICAL
    fi
    printf -v "$1" '%s' "$contenu_lu"
}
interroger infos info
interroger pods pods -o json
interroger conteneurs ps -a -o json
interroger disque imagefsinfo -o json
while IFS="$SEP" read -r nom statut texte; do
    [[ "$statut" == "true" ]] && continue
    case $nom in
        RuntimeReady) signaler $CRITICAL "moteur pas prêt : ${texte}" ;;
        NetworkReady) signaler $CRITICAL "réseau des pods pas prêt : ${texte}" ;;
    esac
done < <(jq -r '.status.conditions[]? | [.type, (.status | tostring), ((.message // "") | gsub("\n"; " ") | .[0:140])] | join("\u001f")' <<< "$infos")
wait $! || lecture_ratee
IFS="$SEP" read -r nombre_pods en_marche < <(jq -rn 'input as $p | input as $c | [([$p.items[]? | select(.state == "SANDBOX_READY")] | length), ([$c.containers[]? | select(.state == "CONTAINER_RUNNING")] | length)] | map(tostring) | join("\u001f")' <<< "${pods}${conteneurs}")
wait $! || lecture_ratee
plantages=0
while IFS="$SEP" read -r nom essais; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    plantages=$((plantages + 1)); signaler $WARNING "${nom} arrêté après ${essais} redémarrages"
done < <(jq -r --argjson relances "$relances" '[.containers[]? | {cle: ((.labels["io.kubernetes.pod.uid"] // .podSandboxId) + "/" + .metadata.name), nom: "\(.labels["io.kubernetes.pod.namespace"] // "?")/\(.labels["io.kubernetes.pod.name"] // "?")(\(.metadata.name))", essai: (.metadata.attempt // 0), etat: .state}]
    | group_by(.cle)[] | max_by(.essai) | select(.etat == "CONTAINER_EXITED" and .essai >= $relances) | [.nom, (.essai | tostring)] | join("\u001f")' <<< "$conteneurs")
wait $! || lecture_ratee
occupe=$(jq -r '[.status.imageFilesystems[]?.usedBytes.value | tonumber] | add // 0' <<< "$disque")
comparer "$((occupe / 1073741824))" "$taille_images" "" "images de $(octets "$occupe")"
mesure pods "$nombre_pods"
mesure conteneurs "$en_marche"
mesure conteneurs_en_echec "$plantages" "" 1
mesure taille_images "$((occupe / 1048576))" "Mo" "$((${taille_images%.*} * 1024))"
conclure "moteur et réseau prêts, ${nombre_pods} pod(s), ${en_marche} conteneur(s), images de $(octets "$occupe")"
