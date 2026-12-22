#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_kubevirt.sh
# Description : Surveille les machines virtuelles KubeVirt d'un cluster
#               Kubernetes : machines censées tourner mais arrêtées ou en
#               erreur, migrations à chaud en échec et état de KubeVirt
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_kubevirt.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-E <valeur>] [-f <n>] [-l <n>] [-g] [-M]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# KubeVirt fait tourner des machines QEMU/KVM dans des pods. Une machine qui ne
# peut pas migrer à chaud (disque local, processeur de l'hôte exposé) sera
# éteinte à la prochaine maintenance de son nœud.
#
# Droits de lecture du compte (RBAC) : kubevirts, virtualmachines,
# virtualmachineinstances, virtualmachineinstancemigrations (kubevirt.io)
#
# Contrôles :
#   - machine censée tourner mais arrêtée, en erreur ou impossible à placer →
#     CRITICAL
#   - machine qui n'arrive pas à démarrer (erreur de synchronisation), ou en
#     démarrage ou en arrêt depuis plus de -l minutes (défaut 15) → CRITICAL
#   - machine en pause → WARNING
#   - migration à chaud en échec depuis moins de -f heures (défaut 24) →
#     WARNING
#   - KubeVirt lui-même indisponible → CRITICAL ; dégradé → WARNING
#   - avec -g / -M, agent invité muet / machine non migrable → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Avant une maintenance de nœud :
#   ./check_k8s_kubevirt.sh -M
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_kubevirt]=/usr/lib/nagios/plugins/check_k8s_kubevirt.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

kubeconfig=""
contexte=""
espace=""
exclusion=""
fenetre_heures=24
lenteur=15
agent=0
migrables=0
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -f  Ancienneté maximale des migrations en échec signalées, en heures (défaut
      24)
  -l  Durée maximale d'un démarrage ou d'un arrêt, en minutes (défaut 15)
  -g  Signaler les machines dont l'agent invité QEMU ne répond pas
  -M  Signaler les machines qui ne peuvent pas migrer à chaud
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:f:l:gMt:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        f) fenetre_heures="$OPTARG" ;;
        l) lenteur="$OPTARG" ;;
        g) agent=1 ;;
        M) migrables=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in fenetre_heures lenteur delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="KubeVirt"
options_kube=()
[[ -n "$kubeconfig" ]] && options_kube+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte" ]] && options_kube+=(--context "$contexte")
portee=(--all-namespaces)
[[ -n "$espace" ]] && portee=(-n "$espace")
journal_kube=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_kube"' EXIT
etat=$OK
problemes=()
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Fonction jq : âge d'une date Kubernetes, en secondes. jq 1.6 se décale d'une
# heure en été si le fuseau n'est pas UTC
export TZ=UTC
readonly DATES='def age: if . == null then 0 else (now - (sub("[.][0-9]+"; "") | fromdateiso8601)) | floor end;'

# Fonctions jq : nom complet d'un objet, une de ses conditions, message raccourci
readonly CONDITIONS='def nom: (if .metadata.namespace then .metadata.namespace + "/" else "" end) + .metadata.name; def cond(t): ([.status.conditions[]? | select(.type == t)] | first) // {status: "", reason: "", message: ""}; def court: (. // "") | tostring | gsub("[\n\t ]+"; " ") | .[0:140];'

# Lit le cluster dans la variable nommée $1 ; ensuite : arguments de kubectl.
# Appelée hors sous-shell pour que ses exit terminent la sonde. Avec
# facultatif=1, un type d'objet absent du cluster rend 1 au lieu de conclure
lire_kube() {
    local contenu_lu erreur_lue motif_lu retour_lu reste_lu=$((BUDGET - SECONDS))
    (( reste_lu < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    (( reste_lu > delai )) && reste_lu=$delai
    contenu_lu=$(timeout "$reste_lu" kubectl "${options_kube[@]}" "${@:2}" 2>"$journal_kube")
    retour_lu=$?
    if (( retour_lu == 0 )); then
        printf -v "$1" '%s' "$contenu_lu"
        return 0
    fi
    (( retour_lu == 124 )) && { echo "CRITICAL - ${prefixe} : API du cluster sans réponse en ${reste_lu} s"; exit $CRITICAL; }
    erreur_lue=$(grep -vE '^(Warning|[EWI][0-9]{4}) ?' "$journal_kube" | tail -1)
    erreur_lue=${erreur_lue:-$(tail -1 "$journal_kube")}
    motif_lu=$erreur_lue
    erreur_lue=$(sed 's/^Error from server ([A-Za-z]*): //' <<< "$erreur_lue" | tr '|' '/' | cut -c1-160)
    case $motif_lu in
        *"have a resource type"*|*"could not find the requested resource"*|*"(NotFound)"*|*"not found"*)
            [[ "${facultatif:-0}" == "1" ]] && return 1
            echo "UNKNOWN - ${prefixe} : absent de ce cluster (${erreur_lue})"; exit $UNKNOWN ;;
        *orbidden*|*nauthorized*|*"must be logged in"*|*"provide credentials"*)
            echo "UNKNOWN - ${prefixe} : droits insuffisants (${erreur_lue})"; exit $UNKNOWN ;;
        *localhost:8080*|*"no such file"*|*"does not exist"*|*"permission denied"*|*"error loading config"*)
            echo "UNKNOWN - ${prefixe} : kubeconfig absent ou illisible par $(id -un) (${erreur_lue})"; exit $UNKNOWN ;;
        *"unable to handle the request"*)
            echo "CRITICAL - ${prefixe} : le service qui fournit ces données au cluster est arrêté (${erreur_lue})"; exit $CRITICAL ;;
        *"unknown flag"*|*"invalid argument"*)
            echo "UNKNOWN - ${prefixe} : ${erreur_lue}"; exit $UNKNOWN ;;
    esac
    echo "CRITICAL - ${prefixe} : cluster injoignable (${erreur_lue})"
    exit $CRITICAL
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

lire_kube installation get kubevirts.kubevirt.io -A -o json
IFS="$SEP" read -r phase disponible degrade texte < <(jq -r "$CONDITIONS"'.items[0] // {} | [(.status.phase // ""), cond("Available").status, cond("Degraded").status, (cond("Degraded").message | court)] | join("\u001f")' <<< "$installation")
wait $! || lecture_ratee
if [[ "$disponible" != "True" ]]; then signaler $CRITICAL "KubeVirt indisponible (phase ${phase:-inconnue})"
elif [[ "$degrade" == "True" ]]; then signaler $WARNING "KubeVirt dégradé : ${texte}"; fi
lire_kube machines get virtualmachines.kubevirt.io "${portee[@]}" -o json
lire_kube instances get virtualmachineinstances.kubevirt.io "${portee[@]}" -o json
lire_kube migrations get virtualmachineinstancemigrations.kubevirt.io "${portee[@]}" -o json
total=0; en_marche=0; fautives=0
while IFS="$SEP" read -r genre nom detail attendue texte age_etat erreur_demarrage; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    case $genre in
        machine)
            total=$((total + 1))
            case $detail in
                Running|Migrating) en_marche=$((en_marche + 1)) ;;
                Paused) fautives=$((fautives + 1)); signaler $WARNING "${nom} en pause" ;;
                Starting|Provisioning|WaitingForVolumeBinding|Stopping|Terminating)
                    if [[ -n "$erreur_demarrage" ]] || (( ${age_etat:-0} > lenteur * 60 )); then
                        fautives=$((fautives + 1)); signaler $CRITICAL "${nom} : ${detail} depuis $(duree "${age_etat:-0}")${erreur_demarrage:+ (${erreur_demarrage})}"
                    fi ;;
                Stopped) [[ "$attendue" == "true" ]] && { fautives=$((fautives + 1)); signaler $CRITICAL "${nom} arrêtée alors qu'elle doit tourner"; } ;;
                *) fautives=$((fautives + 1)); signaler $CRITICAL "${nom} : ${detail}${texte:+ (${texte})}" ;;
            esac ;;
        agent) (( agent == 1 )) && signaler $WARNING "${nom} : agent invité muet" ;;
        fixe) (( migrables == 1 )) && signaler $WARNING "${nom} ne peut pas migrer à chaud${texte:+ : ${texte}}" ;;
        migration) (( detail <= fenetre_heures * 3600 )) && signaler $WARNING "${nom} : migration à chaud en échec il y a $(duree "$detail")${texte:+ (${texte})}" ;;
    esac
done < <(jq -rn "${DATES}${CONDITIONS}"'
    input as $machines | input as $instances | input as $migrations
    | ([$instances.items[] | {key: nom, value: {age: ((.metadata.deletionTimestamp // .metadata.creationTimestamp) | age), erreur: (if .status.phase != "Running" and cond("Synchronized").status == "False" then (cond("Synchronized").message | court) else "" end)}}] | from_entries) as $suivi
    | ($machines.items[] | ["machine", nom, (.status.printableStatus // "sans état"),
        ((.spec.runStrategy == "Always") or .spec.running == true or (.spec.runStrategy == "RerunOnFailure" and .status.printableStatus != "Stopped")), (if cond("Failure").status == "True" then cond("Failure").message elif cond("PodScheduled").status == "False" then cond("PodScheduled").message elif cond("Ready").status == "False" then cond("Ready").message else "" end | court), ($suivi[nom].age // (.metadata.creationTimestamp | age)), ($suivi[nom].erreur // "")]),
      ($instances.items[] | select(.status.phase == "Running") | (if cond("AgentConnected").status != "True" then ["agent", nom, "", "", ""] else empty end), (if cond("LiveMigratable").status == "False" then ["fixe", nom, "", "", (cond("LiveMigratable").message | court)] else empty end)),
      ([$migrations.items[] | {nom: (.metadata.namespace + "/" + .spec.vmiName), m: .}] | group_by(.nom)[] | max_by(.m.metadata.creationTimestamp) | select(.m.status.phase == "Failed") | ["migration", .nom, (.m.metadata.creationTimestamp | age), "", (.m.status.migrationState.failureReason | court)])
    | map(tostring) | join("\u001f")' <<< "${machines}${instances}${migrations}")
wait $! || lecture_ratee
mesure machines "$total"
mesure machines_en_marche "$en_marche"
mesure machines_fautives "$fautives" "" 1
conclure "${total} machine(s) virtuelle(s) dont ${en_marche} en marche, KubeVirt ${phase}"
