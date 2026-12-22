#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_gatekeeper.sh
# Description : Surveille les contraintes OPA Gatekeeper d'un cluster
#               Kubernetes : objets en infraction, modèles en erreur et audit
#               qui ne passe plus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_gatekeeper.sh [-k <valeur>] [-K <valeur>]
#               [-E <valeur>] [-w <n>] [-c <n>] [-a <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une contrainte ne bloque que les nouveaux objets : ceux qui existaient avant
# elle restent en infraction, et seul l'audit périodique les compte. Un modèle
# dont le code Rego est refusé laisse sa contrainte sans effet, sans autre
# signe.
#
# Droits de lecture du compte (RBAC) :
# constrainttemplates.templates.gatekeeper.sh, toutes les ressources de
# constraints.gatekeeper.sh
#
# Contrôles :
#   - infractions relevées par l'audit ≥ -w / -c (défaut 1 / aucun)
#   - modèle en erreur ou pas encore créé → CRITICAL
#   - audit plus vieux que -a minutes (défaut 30) → WARNING : contrôleur
#     d'audit arrêté
#   - -E s'applique au nom de la contrainte, « Type/nom »
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Parc existant, tolérer cinquante écarts :
#   ./check_k8s_gatekeeper.sh -w 50
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_gatekeeper]=/usr/lib/nagios/plugins/check_k8s_gatekeeper.sh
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
seuil_warning=1
seuil_critical=""
age_audit=30
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -w  Infractions avant WARNING (défaut 1)
  -c  Infractions avant CRITICAL (facultatif)
  -a  Âge maximal du dernier audit avant WARNING, en minutes (défaut 30)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:E:w:c:a:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        a) age_audit="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical age_audit delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Gatekeeper"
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

lire_kube modeles get constrainttemplates.templates.gatekeeper.sh -o json
nombre_modeles=0
while IFS="$SEP" read -r nom cree texte; do
    [[ -z "$nom" ]] && continue
    nombre_modeles=$((nombre_modeles + 1))
    [[ "$cree" == "true" && -z "$texte" ]] || signaler $CRITICAL "modèle ${nom} sans effet : ${texte:-type jamais créé}"
done < <(jq -r "$CONDITIONS"'.items[] | [.metadata.name, (.status.created == true | tostring), ([.status.byPod[]?.errors[]?.message] | unique | first | court)] | join("\u001f")' <<< "$modeles")
wait $! || lecture_ratee
(( nombre_modeles == 0 )) && conclure "installé, aucun modèle de contrainte"
total=0; infractions=0; pire=""
if facultatif=1 lire_kube contraintes get constraints -o json; then
    while IFS="$SEP" read -r nom violations audite; do
        [[ -z "$nom" ]] && continue
        [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
        total=$((total + 1)); infractions=$((infractions + violations))
        (( violations > 0 )) && pire+="${pire:+, }${nom} (${violations})"
        if [[ "$audite" == "-1" ]]; then signaler $WARNING "${nom} jamais auditée"
        elif (( audite >= age_audit * 60 )); then signaler $WARNING "${nom} : dernier audit il y a $(duree "$audite")"; fi
    done < <(jq -r "$DATES"'
        [.items[] | [(.kind + "/" + .metadata.name), (.status.totalViolations // 0),
          (if .status.auditTimestamp then (.status.auditTimestamp | age) elif (.metadata.creationTimestamp | age) < 600 then 0 else -1 end)]] | sort_by(-.[1])[] | map(tostring) | join("\u001f")' <<< "$contraintes")
    wait $! || lecture_ratee
fi
comparer "$infractions" "$seuil_warning" "$seuil_critical" "${infractions} infraction(s) : ${pire:0:200}"
mesure contraintes "$total"
mesure infractions "$infractions" "" "$seuil_warning" "$seuil_critical"
conclure "${total} contrainte(s), ${infractions} infraction(s)"
