#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_istio.sh
# Description : Supervise le maillage Istio : plan de contrôle istiod,
#               configurations refusées par les mandataires, expiration de
#               l'autorité racine et pods oubliés hors du maillage
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_istio.sh [-k <valeur>] [-K <valeur>] [-E <valeur>]
#               [-n <valeur>] [-f <n>] [-w <n>] [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une configuration refusée par les mandataires Envoy (xDS reject) ne casse
# rien tout de suite : chacun garde l'ancienne, et la nouvelle règle de routage
# n'est simplement jamais appliquée.
#
# Un pod démarré pendant une panne d'istiod, ou avant l'étiquetage de son
# espace de noms, tourne sans mandataire : ni chiffrement, ni règles d'accès.
#
# Droits de lecture du compte (RBAC) : namespaces, pods, deployments,
# pods/proxy (espace de noms d'Istio)
#
# Contrôles :
#   - aucun istiod prêt → CRITICAL ; une partie seulement → WARNING
#   - configurations refusées ou erreurs d'envoi sur la fenêtre → WARNING
#   - autorité racine : expiration dans moins de -w / -c jours (défaut 60 / 15)
#   - pod sans mandataire dans un espace de noms à injection automatique →
#     WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Ignorer les pods volontairement hors du maillage :
#   ./check_k8s_istio.sh -E '^production/lot-'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_istio]=/usr/lib/nagios/plugins/check_k8s_istio.sh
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
espace="istio-system"
fenetre=15
jours_warning=60
jours_critical=15
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -n  Espace de noms d'Istio (défaut istio-system)
  -f  Fenêtre d'observation des compteurs, en minutes (défaut 15)
  -w  Jours avant l'expiration de l'autorité racine pour WARNING (défaut 60)
  -c  Jours avant l'expiration de l'autorité racine pour CRITICAL (défaut 15)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:E:n:f:w:c:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        w) jours_warning="$OPTARG" ;;
        c) jours_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in fenetre jours_warning jours_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Istio"
options_kube=()
[[ -n "$kubeconfig" ]] && options_kube+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte" ]] && options_kube+=(--context "$contexte")
journal_kube=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_kube"' EXIT
etat=$OK
problemes=()
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_k8s_istio_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local${kubeconfig}${contexte}").etat"
premier_releve=""
[[ -s "$fichier_etat" ]] || premier_releve="premier relevé, hausses connues au prochain passage"

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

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

# Somme d'une métrique au format Prometheus lue dans « metriques » ; $2 : motif
# que les étiquettes doivent contenir. Rend une chaîne vide si elle est absente
metrique() {
    awk -v nom="$1" -v motif="${2:-}" '
        index($0, nom) == 1 && substr($0, length(nom) + 1, 1) ~ /[{ ]/ && (motif == "" || $0 ~ motif) {
            reste = $0
            sub(/^[^{ ]+(\{.*\})? +/, "", reste)
            split(reste, champ, " ")
            somme += champ[1]; vu = 1
        }
        END { if (vu) printf "%.10g", somme }' <<< "$metriques"
}

# Hausse d'un compteur sur les « fenetre » dernières minutes, rangée dans « hausse ».
# Comparer au seul passage précédent ferait retomber l'alerte dès le contrôle
# suivant, avant même qu'elle soit confirmée. Un compteur remis à zéro par un
# redémarrage repart de sa nouvelle valeur ; un compteur qui n'existait pas au
# passage précédent compte en entier
hausse_de() {
    hausse=$(awk -F"$SEP" -v cle="$1" -v valeur="$2" -v debut=$((maintenant - fenetre * 60)) '
        $2 == cle {
            if (vu && $1 >= debut) total += ($3 >= precedent) ? $3 - precedent : $3
            precedent = $3; vu = 1
        }
        END {
            if (vu) total += (valeur >= precedent) ? valeur - precedent : valeur
            else if (NR > 0) total = valeur
            printf "%.0f", total
        }' "$fichier_etat" 2>/dev/null)
    hausse=${hausse:-0}
    releves+=("${maintenant}${SEP}$1${SEP}$2")
}

# Conserve les relevés de la fenêtre, plus le dernier qui la précède
enregistrer() {
    local provisoire
    provisoire=$(mktemp "${fichier_etat}.XXXXXX" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : écriture impossible dans $(dirname "$fichier_etat")"; exit $UNKNOWN; }
    {
        awk -F"$SEP" -v debut=$((maintenant - fenetre * 60)) '
            $1 >= debut { if ($2 in ancien) { print ancien[$2]; delete ancien[$2] } print; next }
            $1 >= debut - 604800 { ancien[$2] = $0 }
            END { for (c in ancien) print ancien[c] }' "$fichier_etat" 2>/dev/null
        (( ${#releves[@]} > 0 )) && printf '%s\n' "${releves[@]}"
    } | sort -t "$SEP" -k1,1n > "$provisoire"
    mv -f "$provisoire" "$fichier_etat"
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
    local texte="$1${premier_releve:+ (${premier_releve})}" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

lire_kube donnees get pods -A -o json
lire_kube espaces get namespaces -o json
IFS="$SEP" read -r total prets < <(jq -r --arg espace "$espace" '[.items[] | select(.metadata.namespace == $espace and .metadata.labels.app == "istiod")] | [length, ([.[] | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length)] | map(tostring) | join("\u001f")' <<< "$donnees")
wait $! || lecture_ratee
if (( total == 0 )); then
    lire_kube deploiements get deployments -n "$espace" -l app=istiod -o name
    [[ -z "$deploiements" ]] && { echo "UNKNOWN - ${prefixe} : istiod absent de ${espace}"; exit $UNKNOWN; }
fi
if (( prets == 0 )); then signaler $CRITICAL "aucun istiod prêt (${total} pod(s))"
elif (( prets < total )); then signaler $WARNING "${prets} istiod prêt(s) sur ${total}"; fi
mandataires=0; refus=0; erreurs=0; restant=""
while read -r pod; do
    [[ -z "$pod" ]] && continue
    lire_kube metriques get --raw "/api/v1/namespaces/${espace}/pods/${pod}:15014/proxy/metrics"
    valeur=$(metrique pilot_xds); mandataires=$((mandataires + ${valeur:-0}))
    valeur=$(metrique pilot_total_xds_rejects); hausse_de "${pod}_refus" "${valeur:-0}"; refus=$((refus + hausse))
    valeur=$(metrique pilot_total_xds_internal_errors); hausse_de "${pod}_erreurs" "${valeur:-0}"; erreurs=$((erreurs + hausse))
    valeur=$(metrique citadel_server_root_cert_expiry_timestamp)
    [[ -n "$valeur" ]] && restant=$(LC_ALL=C awk -v v="$valeur" -v m="$maintenant" 'BEGIN { printf "%d", (v - m) / 86400 }')
done < <(jq -r --arg espace "$espace" '.items[] | select(.metadata.namespace == $espace and .metadata.labels.app == "istiod" and any(.status.conditions[]?; .type == "Ready" and .status == "True")) | .metadata.name' <<< "$donnees")
wait $! || lecture_ratee
enregistrer
(( refus > 0 )) && signaler $WARNING "${refus} configuration(s) refusée(s) par les mandataires en ${fenetre} min"
(( erreurs > 0 )) && signaler $WARNING "${erreurs} erreur(s) interne(s) d'envoi de configuration en ${fenetre} min"
if [[ -n "$restant" ]]; then
    if (( restant < jours_critical )); then signaler $CRITICAL "autorité racine expire dans ${restant} j"
    elif (( restant < jours_warning )); then signaler $WARNING "autorité racine expire dans ${restant} j"; fi
fi
oublies=()
while read -r nom; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    oublies+=("$nom")
done < <(jq -rn '
    input as $pods | input as $espaces
    | ([$espaces.items[] | select(.metadata.labels["istio-injection"] == "enabled" or (.metadata.labels["istio.io/rev"] // "") != "") | .metadata.name]) as $injectes
    | $pods.items[] | select(.metadata.namespace as $e | $injectes | index($e))
    | select(.status.phase == "Running" and .spec.hostNetwork != true and .metadata.annotations["sidecar.istio.io/inject"] != "false" and .metadata.labels["sidecar.istio.io/inject"] != "false")
    | select(any((.spec.containers + (.spec.initContainers // []))[]; .name == "istio-proxy") | not) | .metadata.namespace + "/" + .metadata.name' <<< "${donnees}${espaces}")
wait $! || lecture_ratee
if (( ${#oublies[@]} > 0 )); then
    liste="${oublies[*]:0:5}"
    signaler $WARNING "${#oublies[@]} pod(s) sans mandataire dans un espace à injection automatique : ${liste// /, }"
fi
mesure istiod_prets "$prets"
mesure mandataires_connectes "$mandataires"
mesure configurations_refusees "$refus" "" 1
mesure pods_hors_maillage "${#oublies[@]}" "" 1
conclure "${prets} istiod prêt(s), ${mandataires} mandataire(s) connecté(s)${restant:+, autorité racine valable ${restant} j}"
