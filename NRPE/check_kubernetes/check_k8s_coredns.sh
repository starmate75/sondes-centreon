#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_coredns.sh
# Description : Supervise le DNS interne d'un cluster Kubernetes (CoreDNS) :
#               répliques en service, réponses en erreur, plantages et
#               résolveurs amont en panne
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_coredns.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-l <valeur>] [-P <n>] [-f <n>] [-w <n>] [-c <n>]
#               [-m <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand le DNS du cluster faiblit, toutes les applications tombent avec des
# erreurs qui n'en parlent pas. SERVFAIL est la réponse de CoreDNS quand il
# n'arrive pas à joindre son résolveur amont.
#
# Les métriques sont lues sur chaque pod à travers l'API du cluster : le poller
# n'a pas besoin d'accéder au réseau des pods.
#
# Droits de lecture du compte (RBAC) : pods, deployments, daemonsets,
# pods/proxy (espace de noms de CoreDNS)
#
# Contrôles :
#   - aucun pod CoreDNS prêt → CRITICAL ; une partie seulement → WARNING
#   - part de SERVFAIL sur la fenêtre ≥ -w / -c (défaut 5 / 25 %)
#   - plantage interne (panic) sur la fenêtre → WARNING
#   - tous les résolveurs amont déclarés en panne sur la fenêtre → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Distribution qui étiquette autrement :
#   ./check_k8s_coredns.sh -l app.kubernetes.io/name=coredns
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_coredns]=/usr/lib/nagios/plugins/check_k8s_coredns.sh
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
etiquette="k8s-app=kube-dns"
port_metriques=9153
fenetre=15
seuil_warning=5
seuil_critical=25
minimum=100
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms de CoreDNS (défaut kube-system)
  -l  Étiquette des pods CoreDNS (défaut k8s-app=kube-dns)
  -P  Port des métriques (défaut 9153)
  -f  Fenêtre d'observation des compteurs, en minutes (défaut 15)
  -w  Part de réponses SERVFAIL avant WARNING, en % (défaut 5)
  -c  Part de réponses SERVFAIL avant CRITICAL, en % (défaut 25)
  -m  Réponses sur la fenêtre en dessous desquelles la part n'est pas jugée
      (défaut 100)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:l:P:f:w:c:m:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        l) etiquette="$OPTARG" ;;
        P) port_metriques="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        m) minimum="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in port_metriques fenetre seuil_warning seuil_critical minimum delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="CoreDNS"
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
fichier_etat="/var/tmp/check_k8s_coredns_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local${kubeconfig}${contexte}").etat"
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

lire_kube pods get pods -n "$espace" -l "$etiquette" -o json
IFS="$SEP" read -r total prets < <(jq -r '[(.items | length), ([.items[] | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length)] | map(tostring) | join("\u001f")' <<< "$pods")
wait $! || lecture_ratee
if (( total == 0 )); then
    lire_kube deploiements get deployments,daemonsets -n "$espace" -l "$etiquette" -o name
    [[ -z "$deploiements" ]] && { echo "UNKNOWN - ${prefixe} : rien d'étiqueté ${etiquette} dans ${espace}"; exit $UNKNOWN; }
fi
if (( prets == 0 )); then signaler $CRITICAL "aucun pod CoreDNS prêt (${total} présent(s)), plus de résolution de noms"
elif (( prets < total )); then signaler $WARNING "${prets} pod(s) CoreDNS prêt(s) sur ${total}"; fi
reponses=0; erreurs=0; plantages=0; coupures=0
while read -r pod; do
    [[ -z "$pod" ]] && continue
    lire_kube metriques get --raw "/api/v1/namespaces/${espace}/pods/${pod}:${port_metriques}/proxy/metrics"
    hausse_de "${pod}_reponses" "$(metrique coredns_dns_responses_total)"; reponses=$((reponses + hausse))
    valeur=$(metrique coredns_dns_responses_total 'rcode="SERVFAIL"'); hausse_de "${pod}_servfail" "${valeur:-0}"; erreurs=$((erreurs + hausse))
    valeur=$(metrique coredns_panics_total); hausse_de "${pod}_plantages" "${valeur:-0}"; plantages=$((plantages + hausse))
    valeur=$(metrique coredns_forward_healthcheck_broken_total); hausse_de "${pod}_coupures" "${valeur:-0}"; coupures=$((coupures + hausse))
done < <(jq -r '.items[] | select(any(.status.conditions[]?; .type == "Ready" and .status == "True")) | .metadata.name' <<< "$pods")
wait $! || lecture_ratee
enregistrer
part=0
(( reponses > 0 )) && part=$((erreurs * 100 / reponses))
(( reponses >= minimum )) && comparer "$part" "$seuil_warning" "$seuil_critical" "${part} % de réponses SERVFAIL en ${fenetre} min"
(( plantages > 0 )) && signaler $WARNING "${plantages} plantage(s) interne(s) en ${fenetre} min"
(( coupures > 0 )) && signaler $CRITICAL "tous les résolveurs amont en panne ${coupures} fois en ${fenetre} min"
mesure pods_prets "$prets"
mesure reponses "$reponses"
mesure servfail "$part" "%" "$seuil_warning" "$seuil_critical"
conclure "${prets} pod(s) prêt(s), ${reponses} réponse(s) en ${fenetre} min, ${part} % en erreur"
