#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_bridage_cpu.sh
# Description : Détecte les conteneurs Kubernetes bridés par leur limite de CPU
#               : l'application ralentit alors que le nœud a du processeur
#               libre
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_bridage_cpu.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-E <valeur>] [-f <n>] [-w <n>] [-c <n>] [-m <n>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le noyau découpe le temps en périodes de 100 ms : un conteneur qui a épuisé
# sa limite est gelé jusqu'à la période suivante. La consommation moyenne reste
# modeste, les temps de réponse s'envolent. Aucun autre indicateur ne le
# montre.
#
# Droits de lecture du compte (RBAC) : nodes, nodes/proxy
#
# Contrôles :
#   - part des périodes bridées sur la fenêtre ≥ -w / -c (défaut 25 / 75 %)
#   - premier passage : mémorisation des compteurs, aucun jugement
#   - nœud illisible → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Une seule application :
#   ./check_k8s_bridage_cpu.sh -n production -w 10 -c 50
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_bridage_cpu]=/usr/lib/nagios/plugins/check_k8s_bridage_cpu.sh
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
fenetre=15
seuil_warning=25
seuil_critical=75
minimum=300
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -f  Fenêtre d'observation, en minutes (défaut 15)
  -w  Périodes bridées d'un conteneur avant WARNING, en % (défaut 25)
  -c  Périodes bridées d'un conteneur avant CRITICAL, en % (défaut 75)
  -m  Périodes de 100 ms sur la fenêtre en dessous desquelles rien n'est jugé
      (défaut 300)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:f:w:c:m:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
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
for nombre in fenetre seuil_warning seuil_critical minimum delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Bridage CPU des conteneurs"
options_kube=()
[[ -n "$kubeconfig" ]] && options_kube+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte" ]] && options_kube+=(--context "$contexte")
portee=(--all-namespaces)
[[ -n "$espace" ]] && portee=(-n "$espace")
journal_kube=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
dossier=$(mktemp -d) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -rf "$journal_kube" "$dossier"' EXIT
etat=$OK
problemes=()
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_k8s_bridage_cpu_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local${kubeconfig}${contexte}").etat"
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

# Lit une route de l'agent kubelet de chaque nœud, huit à la fois, à travers
# l'API ; un fichier par nœud dans « dossier ». $1 : route
lire_noeuds() {
    local reste_noeuds
    lire_kube noeuds get nodes -o 'jsonpath={range .items[*]}{.metadata.name}{"\n"}{end}'
    reste_noeuds=$((BUDGET - SECONDS))
    (( reste_noeuds > delai )) && reste_noeuds=$delai
    export route="$1" dossier reste_noeuds
    # shellcheck disable=SC2016
    xargs -r -P 8 -I{} bash -c 'timeout "$reste_noeuds" kubectl "${@:2}" get --raw "/api/v1/nodes/$1/proxy${route}" > "${dossier}/$1" 2> "${dossier}/$1.erreur" || rm -f "${dossier}/$1"' _ {} "${options_kube[@]}" <<< "$noeuds"
    local noeud muets=0 total_noeuds=0 refus=""
    while read -r noeud; do
        [[ -z "$noeud" ]] && continue
        total_noeuds=$((total_noeuds + 1))
        [[ -s "${dossier}/${noeud}" ]] && continue
        muets=$((muets + 1))
        grep -qi forbidden "${dossier}/${noeud}.erreur" && refus="droit nodes/proxy exigé"
    done <<< "$noeuds"
    if (( muets == total_noeuds )); then
        echo "UNKNOWN - ${prefixe} : aucun nœud lu (${refus:-$(head -1 "${dossier}/${noeud}.erreur" | tr '|' '/' | cut -c1-140)})"
        exit $UNKNOWN
    fi
    (( muets > 0 )) && signaler $UNKNOWN "${muets} nœud(s) sur ${total_noeuds} illisible(s)"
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

lire_noeuds /metrics/cadvisor
total=0; maximum=0; brides=0
while IFS="$SEP" read -r nom periodes bridees; do
    [[ -z "$nom" ]] && continue
    [[ -n "$espace" && "$nom" != "${espace}/"* ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    (( bridees == 0 )) && continue
    hausse_de "${nom}_periodes" "$periodes"; ecoulees=$hausse
    hausse_de "${nom}_bridees" "$bridees"
    [[ -n "$premier_releve" ]] && continue
    (( ecoulees >= minimum )) || continue
    part=$((hausse * 100 / ecoulees))
    (( part > maximum )) && maximum=$part
    (( part >= seuil_warning )) && brides=$((brides + 1))
    comparer "$part" "$seuil_warning" "$seuil_critical" "${nom} bridé ${part} % du temps"
done < <(find "$dossier" -type f ! -name '*.erreur' -exec cat {} + | awk '
    /^container_cpu_cfs_(throttled_)?periods_total\{/ {
        if (!match($0, /container="[^"]+"/)) next
        conteneur = substr($0, RSTART + 11, RLENGTH - 12)
        match($0, /namespace="[^"]*"/); espace = substr($0, RSTART + 11, RLENGTH - 12)
        match($0, /pod="[^"]*"/); pod = substr($0, RSTART + 5, RLENGTH - 6)
        cle = espace "/" pod "(" conteneur ")"
        reste = $0; sub(/^.*\} +/, "", reste); split(reste, champ, " ")
        if ($0 ~ /^container_cpu_cfs_throttled/) bridees[cle] = champ[1]; else periodes[cle] = champ[1]
    }
    END { for (c in periodes) printf "%s\037%.0f\037%.0f\n", c, periodes[c], bridees[c] }')
enregistrer
mesure conteneurs_limites "$total"
mesure conteneurs_brides "$brides" "" 1
mesure bridage_maximal "$maximum" "%" "$seuil_warning" "$seuil_critical"
conclure "${total} conteneur(s) à CPU limité, bridage maximal ${maximum} % en ${fenetre} min"
