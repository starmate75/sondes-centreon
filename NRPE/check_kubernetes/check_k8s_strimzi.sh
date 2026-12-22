#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_strimzi.sh
# Description : Surveille les objets de l'opérateur Kafka Strimzi : grappes,
#               connecteurs, rubriques et utilisateurs pas prêts,
#               avertissements et opérateur muet
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_strimzi.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-E <valeur>] [-m <n>] [-a] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une rubrique ou un utilisateur Kafka déclaré mais refusé par l'opérateur
# reste un fichier sans effet : l'application, elle, échoue à se connecter. La
# santé des courtiers eux-mêmes relève de check_kafka_kraft.sh.
#
# Droits de lecture du compte (RBAC) : ressources de kafka.strimzi.io
#
# Contrôles :
#   - grappe Kafka, Connect ou MirrorMaker pas prête depuis -m minutes (défaut
#     15) → CRITICAL
#   - connecteur, rubrique ou utilisateur pas prêt → WARNING
#   - objet modifié mais pas repris par l'opérateur depuis -m minutes → WARNING
#     : opérateur arrêté
#   - réconciliation suspendue par annotation : comptée
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Avec les avertissements de l'opérateur :
#   ./check_k8s_strimzi.sh -a
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_strimzi]=/usr/lib/nagios/plugins/check_k8s_strimzi.sh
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
minutes=15
avertissements=0
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -m  Durée d'un état anormal avant alerte, en minutes (défaut 15)
  -a  Signaler les avertissements de l'opérateur (options dépréciées,
      réplication faible)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:m:at:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
        a) avertissements=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in minutes delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Strimzi"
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

objets=""; types=0
for type in kafkas kafkaconnects kafkamirrormaker2s kafkaconnectors kafkatopics kafkausers; do
    facultatif=1 lire_kube lot get "${type}.kafka.strimzi.io" "${portee[@]}" -o json && { types=$((types + 1)); objets+="$lot"; }
done
(( types == 0 )) && { echo "UNKNOWN - ${prefixe} : Strimzi absent de ce cluster"; exit $UNKNOWN; }
total=0; anormaux=0; pauses=0
while IFS="$SEP" read -r type nom pret depuis texte averti suspendu retard; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    [[ "$suspendu" == "true" ]] && { pauses=$((pauses + 1)); continue; }
    if [[ "$pret" != "True" ]]; then
        (( depuis < minutes * 60 )) && continue
        anormaux=$((anormaux + 1)); gravite=$WARNING
        [[ "$type" =~ ^(Kafka|KafkaConnect|KafkaMirrorMaker2)$ ]] && gravite=$CRITICAL
        signaler $gravite "${type} ${nom} pas prêt : ${texte:-aucun état, opérateur arrêté ?}"
    elif [[ "$retard" == "true" ]]; then signaler $WARNING "${type} ${nom} modifié, pas encore repris par l'opérateur"
    elif (( avertissements == 1 )) && [[ -n "$averti" ]]; then signaler $WARNING "${type} ${nom} : ${averti}"; fi
done < <(jq -r "${DATES}${CONDITIONS}"'
    .items[] | cond("Ready") as $c | cond("NotReady") as $n
    | [.kind, nom, (if $c.status == "True" then "True" else "False" end), ((($n.lastTransitionTime // $c.lastTransitionTime) // .metadata.creationTimestamp) | age),
       ((if $n.message != "" then $n.message else $c.message end) | court), (cond("Warning").message | court), (cond("ReconciliationPaused").status == "True"),
       (.status.observedGeneration != null and .status.observedGeneration < .metadata.generation and ((.metadata.managedFields // []) | map(.time // empty) | max | age) > 900)]
    | map(tostring) | join("\u001f")' <<< "$objets")
wait $! || lecture_ratee
mesure objets_strimzi "$total"
mesure objets_pas_prets "$anormaux" "" 1
mesure objets_en_pause "$pauses"
conclure "${total} objet(s) Kafka prêt(s), ${pauses} en pause"
