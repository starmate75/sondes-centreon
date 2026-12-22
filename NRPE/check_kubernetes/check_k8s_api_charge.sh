#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_api_charge.sh
# Description : Mesure la charge du serveur d'API Kubernetes : requêtes
#               refusées par la régulation, erreurs internes et files d'attente
#               saturées
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_api_charge.sh [-k <valeur>] [-K <valeur>] [-f <n>]
#               [-w <n>] [-c <n>] [-e <n>] [-x <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un opérateur mal écrit qui relit tout le cluster en boucle suffit à saturer
# l'API : elle se protège en refusant des requêtes (HTTP 429), et ce sont les
# autres contrôleurs qui prennent du retard. /readyz reste au vert.
#
# Derrière un répartiteur de charge, chaque passage lit un serveur d'API
# différent : viser un serveur précis avec un contexte dédié (-K) par serveur.
#
# Droits de lecture du compte (RBAC) : route /metrics (nonResourceURLs)
#
# Contrôles :
#   - requêtes refusées par la régulation sur la fenêtre ≥ -w / -c (défaut 1 /
#     1000), avec le niveau de priorité touché
#   - part de réponses 5xx sur la fenêtre ≥ -e / -x (défaut 1 / 10 %)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Un serveur précis :
#   ./check_k8s_api_charge.sh -K api-1
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_api_charge]=/usr/lib/nagios/plugins/check_k8s_api_charge.sh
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
fenetre=15
refus_warning=1
refus_critical=1000
erreurs_warning=1
erreurs_critical=10
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -f  Fenêtre d'observation des compteurs, en minutes (défaut 15)
  -w  Requêtes refusées (429) sur la fenêtre avant WARNING (défaut 1)
  -c  Requêtes refusées (429) sur la fenêtre avant CRITICAL (défaut 1000)
  -e  Part de réponses 5xx avant WARNING, en % (défaut 1)
  -x  Part de réponses 5xx avant CRITICAL, en % (défaut 10)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:f:w:c:e:x:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        w) refus_warning="$OPTARG" ;;
        c) refus_critical="$OPTARG" ;;
        e) erreurs_warning="$OPTARG" ;;
        x) erreurs_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in fenetre refus_warning refus_critical erreurs_warning erreurs_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Charge de l'API Kubernetes"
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
fichier_etat="/var/tmp/check_k8s_api_charge_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local${kubeconfig}${contexte}").etat"
premier_releve=""
[[ -s "$fichier_etat" ]] || premier_releve="premier relevé, hausses connues au prochain passage"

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

# Valeurs d'une métrique par étiquette : « valeur de $2 <US> somme », une par ligne ;
# $3 : motif que les étiquettes doivent contenir
etiquettes() {
    awk -v nom="$1" -v cle="$2" -v motif="${3:-}" -v sep="$SEP" '
        index($0, nom "{") == 1 && (motif == "" || $0 ~ motif) {
            reste = $0
            sub(/^[^{ ]+\{.*\} +/, "", reste)
            split(reste, champ, " ")
            if (!match($0, "[{,]" cle "=\"[^\"]*\"")) next
            etiquette = substr($0, RSTART + length(cle) + 3, RLENGTH - length(cle) - 4)
            somme[etiquette] += champ[1]
        }
        END { for (e in somme) printf "%s%s%.10g\n", e, sep, somme[e] }' <<< "$metriques" | sort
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

lire_kube metriques get --raw /metrics
identite=$(metrique process_start_time_seconds)
[[ -z "$identite" ]] && { echo "UNKNOWN - ${prefixe} : métriques du serveur d'API absentes"; exit $UNKNOWN; }
hausse_de requetes "$(metrique apiserver_request_total)"; requetes=$hausse
valeur=$(metrique apiserver_request_total 'code="5'); hausse_de erreurs "${valeur:-0}"; erreurs=$hausse
refusees=0; niveaux=""
while IFS="$SEP" read -r niveau valeur; do
    [[ -z "$niveau" ]] && continue
    hausse_de "refus_${niveau}" "$valeur"
    (( hausse > 0 )) && niveaux+="${niveaux:+, }${niveau}"
    refusees=$((refusees + hausse))
done < <(etiquettes apiserver_flowcontrol_rejected_requests_total priority_level)
enregistrer
en_file=$(metrique apiserver_flowcontrol_current_inqueue_requests)
part=$(LC_ALL=C awk -v e="$erreurs" -v r="$requetes" 'BEGIN { printf "%.1f", (r > 0 ? e * 100 / r : 0) }')
comparer "$refusees" "$refus_warning" "$refus_critical" "${refusees} requête(s) refusée(s) en ${fenetre} min (niveau ${niveaux})"
comparer "$part" "$erreurs_warning" "$erreurs_critical" "${part} % de réponses en erreur interne en ${fenetre} min"
mesure requetes "$requetes"
mesure requetes_refusees "$refusees" "" "$refus_warning" "$refus_critical"
mesure requetes_en_file "${en_file:-0}"
mesure erreurs_internes "$part" "%" "$erreurs_warning" "$erreurs_critical"
conclure "${requetes} requête(s) en ${fenetre} min, aucune refusée, ${part} % en erreur"
