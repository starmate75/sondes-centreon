#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_argo_workflows.sh
# Description : Surveille Argo Workflows : dernière exécution de chaque tâche
#               planifiée en échec, exécutions trop longues et exécutions qui
#               ne démarrent plus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_argo_workflows.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-E <valeur>] [-f <n>] [-d <n>] [-m <n>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un CronWorkflow en échec chaque nuit n'alerte personne : l'exécution suivante
# part à l'heure prévue. La sonde ne regarde que la dernière exécution terminée
# de chaque tâche, pour s'éteindre dès que l'une réussit.
#
# Droits de lecture du compte (RBAC) : workflows.argoproj.io,
# cronworkflows.argoproj.io
#
# Contrôles :
#   - dernière exécution d'une tâche planifiée en échec → CRITICAL ; exécution
#     lancée à la main en échec → WARNING (depuis moins de -f heures)
#   - CronWorkflow que le contrôleur n'arrive pas à lancer → CRITICAL ;
#     suspendu : compté
#   - exécution jamais démarrée au bout de -m minutes (défaut 15) → CRITICAL :
#     contrôleur arrêté ou cluster plein
#   - exécution plus longue que -d minutes (défaut 720) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Traitements longs :
#   ./check_k8s_argo_workflows.sh -n calcul -d 2880
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_argo_workflows]=/usr/lib/nagios/plugins/check_k8s_argo_workflows.sh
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
duree_max=720
minutes=15
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -f  Ancienneté maximale des échecs signalés, en heures (défaut 24)
  -d  Durée d'une exécution avant WARNING, en minutes (défaut 720)
  -m  Attente d'une exécution avant CRITICAL, en minutes (défaut 15)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:f:d:m:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        f) fenetre_heures="$OPTARG" ;;
        d) duree_max="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in fenetre_heures duree_max minutes delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Argo Workflows"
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

lire_kube executions get workflows.argoproj.io "${portee[@]}" -o json
lire_kube planifies get cronworkflows.argoproj.io "${portee[@]}" -o json
total=0; echecs=0; en_cours=0; planifiees=0; arretees=0
while IFS="$SEP" read -r genre nom phase secondes texte; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    case $genre in
        planifiee|manuelle)
            total=$((total + 1))
            [[ "$phase" == "Failed" || "$phase" == "Error" ]] || continue
            (( secondes > fenetre_heures * 3600 )) && continue
            echecs=$((echecs + 1)); gravite=$WARNING
            [[ "$genre" == "planifiee" ]] && gravite=$CRITICAL
            signaler $gravite "${nom} en échec il y a $(duree "$secondes")${texte:+ : ${texte}}" ;;
        cours) en_cours=$((en_cours + 1)); comparer "$((secondes / 60))" "$duree_max" "" "${nom} tourne depuis $(duree "$secondes")" ;;
        attente) comparer "$((secondes / 60))" "" "$minutes" "${nom} attend de démarrer depuis $(duree "$secondes")${texte:+ : ${texte}}" ;;
        suspendu) planifiees=$((planifiees + 1)); arretees=$((arretees + 1)) ;;
        cron) planifiees=$((planifiees + 1)); [[ -n "$texte" ]] && signaler $CRITICAL "${nom} impossible à lancer : ${texte}" ;;
    esac
done < <(jq -rn "${DATES}${CONDITIONS}"'
    input as $executions | input as $planifies
    | ([$executions.items[] | . + {tache: (.metadata.labels["workflows.argoproj.io/cron-workflow"] // "")}]) as $e
    | ($e | map(select(.status.finishedAt != null)) | (map(select(.tache != "")) | group_by(.metadata.namespace + "/" + .tache)[] | max_by(.status.finishedAt) | ["planifiee", (.metadata.namespace + "/" + .tache), .status.phase, (.status.finishedAt | age), (.status.message | court)]),
        (map(select(.tache == ""))[] | ["manuelle", nom, .status.phase, (.status.finishedAt | age), (.status.message | court)])),
      ($e[] | select(.status.finishedAt == null) | if .status.phase == "Running" then ["cours", nom, "", (.status.startedAt | age), ""] else ["attente", nom, "", (.metadata.creationTimestamp | age), (.status.message | court)] end),
      ($planifies.items[] | if .spec.suspend == true then ["suspendu", nom, "", 0, ""] else ["cron", nom, "", 0, (if cond("SubmissionError").status == "True" then cond("SubmissionError").message elif cond("SpecError").status == "True" then cond("SpecError").message else "" end | court)] end)
    | map(tostring) | join("\u001f")' <<< "${executions}${planifies}")
wait $! || lecture_ratee
mesure executions_terminees "$total"
mesure executions_en_echec "$echecs" "" 1
mesure executions_en_cours "$en_cours"
mesure taches_planifiees "$planifiees"
conclure "${planifiees} tâche(s) planifiée(s) dont ${arretees} suspendue(s), ${en_cours} exécution(s) en cours, aucun échec récent"
