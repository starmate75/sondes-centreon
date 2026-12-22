#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_cilium.sh
# Description : Supervise le réseau Cilium d'un cluster Kubernetes : agents
#               absents ou pas prêts, points d'accès mal configurés, nœuds
#               injoignables et contrôleurs internes en échec
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_cilium.sh [-k <valeur>] [-K <valeur>] [-n <valeur>]
#               [-P <n>] [-f <n>] [-w <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un agent Cilium arrêté ne coupe pas les pods déjà en place : seuls les
# nouveaux pods du nœud restent sans réseau, et les politiques ne sont plus
# mises à jour.
#
# Les métriques des agents (prometheus.enabled=true) ajoutent les nœuds
# injoignables et les paquets rejetés ; sans elles, la sonde le signale dans sa
# sortie et juge le reste.
#
# Droits de lecture du compte (RBAC) : nodes, pods, daemonsets, pods/proxy
# (espace de noms de Cilium), ciliumendpoints.cilium.io
#
# Contrôles :
#   - nœud prêt sans agent Cilium prêt → CRITICAL
#   - opérateur Cilium sans aucun pod prêt → CRITICAL
#   - point d'accès hors de l'état « ready » → WARNING
#   - avec les métriques : nœud injoignable depuis un agent → CRITICAL,
#     contrôleur interne en échec → WARNING, paquets rejetés ≥ -w
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Alerter au-delà de mille paquets rejetés :
#   ./check_k8s_cilium.sh -w 1000
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_cilium]=/usr/lib/nagios/plugins/check_k8s_cilium.sh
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
espace="kube-system"
port_metriques=9962
fenetre=15
rejets=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms de Cilium (défaut kube-system)
  -P  Port des métriques des agents (défaut 9962)
  -f  Fenêtre d'observation des paquets rejetés, en minutes (défaut 15)
  -w  Paquets rejetés hors politique sur la fenêtre avant WARNING (facultatif)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:P:f:w:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        P) port_metriques="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        w) rejets="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in port_metriques fenetre rejets delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Cilium"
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
fichier_etat="/var/tmp/check_k8s_cilium_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local${kubeconfig}${contexte}").etat"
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

lire_kube noeuds get nodes -o json
lire_kube pods get pods -n "$espace" -l 'k8s-app in (cilium),app.kubernetes.io/part-of=cilium' -o json
[[ "$(jq '.items | length' <<< "$pods")" == "0" ]] && lire_kube pods get pods -n "$espace" -l k8s-app=cilium -o json
if [[ "$(jq '.items | length' <<< "$pods")" == "0" ]]; then
    lire_kube installation get daemonsets -n "$espace" -l k8s-app=cilium -o name
    [[ -z "$installation" ]] && { echo "UNKNOWN - ${prefixe} : Cilium absent de ${espace}"; exit $UNKNOWN; }
fi
lire_kube operateur get pods -n "$espace" -l io.cilium/app=operator -o json
lire_kube acces get ciliumendpoints.cilium.io -A -o json
agents=0; manquants=()
while IFS="$SEP" read -r noeud pret; do
    [[ -z "$noeud" ]] && continue
    if [[ "$pret" == "true" ]]; then agents=$((agents + 1)); else manquants+=("$noeud"); fi
done < <(jq -rn '
    input as $noeuds | input as $pods
    | ([$pods.items[] | select(any(.status.conditions[]?; .type == "Ready" and .status == "True")) | .spec.nodeName]) as $servis
    | $noeuds.items[] | .metadata.name as $n | [$n, (($servis | index($n)) != null | tostring)] | join("\u001f")' <<< "${noeuds}${pods}")
wait $! || lecture_ratee
(( ${#manquants[@]} > 0 )) && signaler $CRITICAL "${#manquants[@]} nœud(s) sans agent Cilium prêt : ${manquants[*]:0:5}"
[[ "$(jq '[.items[] | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length' <<< "$operateur")" == "0" ]] && signaler $CRITICAL "aucun opérateur Cilium prêt : plus d'adresse attribuée aux nouveaux pods"
IFS="$SEP" read -r points mauvais exemples < <(jq -r '[.items[] | {nom: (.metadata.namespace + "/" + .metadata.name), etat: (.status.state // "inconnu")}] | [length, ([.[] | select(.etat != "ready")] | length), ([.[] | select(.etat != "ready") | .nom + " (" + .etat + ")"] | .[0:3] | join(", "))] | map(tostring) | join("\u001f")' <<< "$acces")
wait $! || lecture_ratee
(( mauvais > 0 )) && signaler $WARNING "${mauvais} point(s) d'accès pas prêt(s) : ${exemples}"
rejets_fenetre=0; injoignables=0; sans_metriques=0
while IFS="$SEP" read -r pod noeud; do
    [[ -z "$pod" ]] && continue
    metriques=$(timeout "$delai" kubectl "${options_kube[@]}" get --raw "/api/v1/namespaces/${espace}/pods/${pod}:${port_metriques}/proxy/metrics" 2>/dev/null) || { sans_metriques=$((sans_metriques + 1)); continue; }
    (( SECONDS > BUDGET - 10 )) && { signaler $UNKNOWN "métriques des agents lues en partie seulement"; break; }
    valeur=$(metrique cilium_unreachable_nodes); valeur=${valeur:-$(metrique cilium_node_health_connectivity_status 'status="unreachable"')}
    (( ${valeur:-0} > 0 )) && { injoignables=$((injoignables + valeur)); signaler $CRITICAL "${valeur} nœud(s) injoignable(s) depuis ${noeud}"; }
    valeur=$(metrique cilium_controllers_failing)
    (( ${valeur:-0} > 0 )) && signaler $WARNING "${valeur} contrôleur(s) interne(s) en échec sur ${noeud}"
    # « Policy denied » est le travail normal d'une politique, « Unsupported L3 » l'IPv6 d'un cluster en IPv4
    valeur=$(awk '/^cilium_drop_count_total\{/ && !/Policy denied|Unsupported L3 protocol/ { t += $NF } END { printf "%.0f", t }' <<< "$metriques")
    hausse_de "${pod}_rejets" "${valeur:-0}"; rejets_fenetre=$((rejets_fenetre + hausse))
done < <(jq -r '.items[] | select(any(.status.conditions[]?; .type == "Ready" and .status == "True")) | [.metadata.name, .spec.nodeName] | join("\u001f")' <<< "$pods")
wait $! || lecture_ratee
enregistrer
comparer "$rejets_fenetre" "$rejets" "" "${rejets_fenetre} paquet(s) rejeté(s) hors politique en ${fenetre} min"
mesure agents_prets "$agents"
mesure points_acces "$points"
mesure points_acces_pas_prets "$mauvais" "" 1
if (( sans_metriques < agents )); then mesure noeuds_injoignables "$injoignables" "" "" 1; mesure paquets_rejetes "$rejets_fenetre" "" "$rejets"; fi
conclure "${agents} agent(s) prêt(s), ${points} point(s) d'accès$( (( sans_metriques > 0 )) && echo ", métriques de ${sans_metriques} agent(s) inaccessibles")"
