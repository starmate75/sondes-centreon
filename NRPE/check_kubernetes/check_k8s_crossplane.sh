#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_crossplane.sh
# Description : Surveille Crossplane : fournisseurs et fonctions en panne,
#               ressources d'infrastructure qui ne se synchronisent plus ou
#               jamais prêtes
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_crossplane.sh [-k <valeur>] [-K <valeur>]
#               [-E <valeur>] [-m <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Crossplane gère des ressources hors du cluster (bases, réseaux, comptes
# cloud). Des identifiants expirés chez le fournisseur ne cassent rien
# d'existant, mais plus aucune modification déclarée n'est appliquée.
#
# Droits de lecture du compte (RBAC) : ressources de pkg.crossplane.io, et
# celles des fournisseurs (catégories managed et composite)
#
# Contrôles :
#   - fournisseur, fonction ou configuration pas installé ou malade → CRITICAL
#   - ressource gérée ou composée non synchronisée depuis -m minutes (défaut
#     30) → CRITICAL, avec le message du fournisseur
#   - ressource synchronisée mais pas prête depuis -m minutes → WARNING
#   - ressource en pause (annotation crossplane.io/paused) : comptée
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Créations lentes (bases de données managées) :
#   ./check_k8s_crossplane.sh -m 60
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_crossplane]=/usr/lib/nagios/plugins/check_k8s_crossplane.sh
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
exclusion=""
minutes=30
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -m  Durée d'un état anormal avant alerte, en minutes (défaut 30)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:E:m:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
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

prefixe="Crossplane"
options_kube=()
[[ -n "$kubeconfig" ]] && options_kube+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte" ]] && options_kube+=(--context "$contexte")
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

lire_kube paquets get providers.pkg.crossplane.io,functions.pkg.crossplane.io,configurations.pkg.crossplane.io -o json
nombre_paquets=0
while IFS="$SEP" read -r type nom installe sain depuis texte; do
    [[ -z "$nom" ]] && continue
    nombre_paquets=$((nombre_paquets + 1))
    [[ "$installe" == "True" && "$sain" == "True" ]] && continue
    (( depuis < 300 )) && continue
    signaler $CRITICAL "${type} ${nom} $([[ "$installe" == "True" ]] && echo "malade" || echo "pas installé") : ${texte:-aucun état}"
done < <(jq -r "${DATES}${CONDITIONS}"'.items[] | cond("Installed") as $i | cond("Healthy") as $h
    | [.kind, nom, $i.status, $h.status, (.metadata.creationTimestamp | age), ((if $i.status != "True" then $i.message else $h.message end) | court)] | map(tostring) | join("\u001f")' <<< "$paquets")
wait $! || lecture_ratee
objets=""
for categorie in managed composite; do
    facultatif=1 lire_kube lot get "$categorie" -A -o json && objets+="$lot"
done
total=0; desynchronisees=0; pauses=0
if [[ -n "$objets" ]]; then
    while IFS="$SEP" read -r nom synchro pret depuis_synchro depuis_pret texte pause; do
        [[ -z "$nom" ]] && continue
        [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
        total=$((total + 1))
        [[ "$pause" == "true" ]] && { pauses=$((pauses + 1)); continue; }
        if [[ "$synchro" != "True" ]]; then
            (( depuis_synchro < minutes * 60 )) && continue
            desynchronisees=$((desynchronisees + 1)); signaler $CRITICAL "${nom} non synchronisée depuis $(duree "$depuis_synchro") : ${texte}"
        elif [[ "$pret" == "False" ]]; then
            (( depuis_pret >= minutes * 60 )) && signaler $WARNING "${nom} pas prête depuis $(duree "$depuis_pret")"
        fi
    done < <(jq -r "${DATES}${CONDITIONS}"'
        .items[] | cond("Synced") as $s | cond("Ready") as $p
        | [(.kind + "/" + nom), $s.status, $p.status, (($s.lastTransitionTime // .metadata.creationTimestamp) | age), (($p.lastTransitionTime // .metadata.creationTimestamp) | age), ($s.message | court), (.metadata.annotations["crossplane.io/paused"] == "true")]
        | map(tostring) | join("\u001f")' <<< "$objets")
    wait $! || lecture_ratee
fi
mesure paquets "$nombre_paquets"
mesure ressources "$total"
mesure ressources_desynchronisees "$desynchronisees" "" "" 1
conclure "${nombre_paquets} paquet(s) sain(s), ${total} ressource(s) synchronisée(s), ${pauses} en pause"
