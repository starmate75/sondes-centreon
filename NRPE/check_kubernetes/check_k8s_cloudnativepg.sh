#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_cloudnativepg.sh
# Description : Surveille les grappes PostgreSQL de l'opérateur CloudNativePG :
#               instances manquantes, bascule en cours, archivage des journaux
#               arrêté et sauvegarde trop ancienne
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_cloudnativepg.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-E <valeur>] [-a <n>] [-w <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'opérateur répare beaucoup de choses seul, mais pas un archivage des
# journaux (WAL) cassé : la base continue d'écrire, son disque se remplit, et
# la restauration à un instant donné devient impossible.
#
# Droits de lecture du compte (RBAC) : clusters.postgresql.cnpg.io
#
# Contrôles :
#   - aucune instance prête → CRITICAL ; une partie seulement → WARNING
#   - archivage continu des journaux en échec → CRITICAL
#   - dernière sauvegarde en échec → WARNING ; plus vieille que -a heures
#     (facultatif), ou absente → CRITICAL
#   - bascule inachevée (primaire voulu différent du primaire réel) → WARNING
#   - phase anormale de la grappe → WARNING, avec le motif donné par
#     l'opérateur
#   - certificat expirant dans moins de -w jours (défaut 10) → WARNING :
#     l'opérateur les renouvelle 7 jours avant
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Une sauvegarde par nuit exigée :
#   ./check_k8s_cloudnativepg.sh -a 26
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_cloudnativepg]=/usr/lib/nagios/plugins/check_k8s_cloudnativepg.sh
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
age_sauvegarde=""
jours=10
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -a  Âge maximal de la dernière sauvegarde réussie, en heures (facultatif)
  -w  Jours avant expiration d'un certificat de la grappe pour WARNING (défaut
      10)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:a:w:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        a) age_sauvegarde="$OPTARG" ;;
        w) jours="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in age_sauvegarde jours delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="CloudNativePG"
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

lire_kube donnees get clusters.postgresql.cnpg.io "${portee[@]}" -o json
total=0; instances_pretes=0
while IFS="$SEP" read -r nom voulues pretes phase motif primaire cible archivage texte_archivage sauvegarde texte_sauvegarde age_derniere restant arretee; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); instances_pretes=$((instances_pretes + pretes))
    [[ "$arretee" == "true" ]] && { signaler $WARNING "${nom} mise en sommeil (hibernation)"; continue; }
    if (( pretes == 0 )); then signaler $CRITICAL "${nom} : aucune instance prête sur ${voulues} (${phase})"
    elif (( pretes < voulues )); then signaler $WARNING "${nom} : ${pretes} instance(s) prête(s) sur ${voulues} (${phase})"
    elif [[ "$phase" != "Cluster in healthy state" ]]; then signaler $WARNING "${nom} : ${phase}${motif:+, ${motif}}"; fi
    [[ -n "$cible" && "$cible" != "$primaire" ]] && signaler $WARNING "${nom} : bascule inachevée de ${primaire:-?} vers ${cible}"
    [[ "$archivage" == "False" ]] && signaler $CRITICAL "${nom} : archivage des journaux en échec (${texte_archivage})"
    [[ "$sauvegarde" == "False" ]] && signaler $WARNING "${nom} : dernière sauvegarde en échec (${texte_sauvegarde})"
    if [[ -n "$age_sauvegarde" ]]; then
        if [[ "$age_derniere" == "-1" ]]; then signaler $CRITICAL "${nom} : aucune sauvegarde réussie"
        else comparer "$((age_derniere / 3600))" "" "$age_sauvegarde" "${nom} : dernière sauvegarde réussie il y a $(duree "$age_derniere")"; fi
    fi
    [[ -n "$restant" ]] && (( restant < jours )) && signaler $WARNING "${nom} : certificat expire dans ${restant} j"
done < <(jq -r "${DATES}${CONDITIONS}"'
    # Dates de certificat au format Go : « 2027-03-22 14:50:00 +0000 UTC »
    def jours_go: capture("^(?<d>[0-9-]+) (?<h>[0-9:]+)") | ((.d + "T" + .h + "Z" | fromdateiso8601) - now) / 86400 | floor;
    .items[] | cond("ContinuousArchiving") as $a | cond("LastBackupSucceeded") as $s
    | [nom, .spec.instances, (.status.readyInstances // 0), (.status.phase // "sans état"), (.status.phaseReason | court), (.status.currentPrimary // ""), (.status.targetPrimary // ""),
       $a.status, ($a.message | court), $s.status, ($s.message | court),
       (([.status.lastSuccessfulBackup // empty, (.status.lastSuccessfulBackupByMethod // {})[]] | max) as $d | if $d then ($d | age) else -1 end),
       ([(.status.certificates.expirations // {})[] | jours_go] | min // ""), (.metadata.annotations["cnpg.io/hibernation"] == "on")]
    | map(tostring) | join("\u001f")' <<< "$donnees")
wait $! || lecture_ratee
mesure grappes "$total"
mesure instances_pretes "$instances_pretes"
conclure "${total} grappe(s) PostgreSQL saine(s), ${instances_pretes} instance(s) prête(s)"
