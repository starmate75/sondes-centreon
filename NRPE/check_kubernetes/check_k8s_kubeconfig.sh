#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_kubeconfig.sh
# Description : Vérifie les accès contenus dans un fichier kubeconfig :
#               expiration du certificat client, du jeton et de l'autorité,
#               puis connexion réelle au cluster
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_kubeconfig.sh [-k <valeur>] [-K <valeur>] [-w <n>]
#               [-c <n>] [-L] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un kubeconfig d'administration livré par kubeadm ou K3s contient un
# certificat valable un an. Le jour où il expire, les déploiements automatiques
# et toutes les sondes Kubernetes cessent ensemble.
#
# Les accès délégués à un programme (exec : AWS, GCP, Azure…) n'ont pas de date
# propre : seule la connexion les vérifie.
#
# Contrôles :
#   - certificat client, jeton ou autorité expiré → CRITICAL ; dans moins de -w
#     / -c jours (défaut 30 / 7)
#   - connexion refusée par le cluster (accès révoqué) → CRITICAL ; cluster
#     injoignable → CRITICAL
#   - fichier absent, illisible ou contexte inconnu → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Celui d'un outil de déploiement :
#   ./check_k8s_kubeconfig.sh -k /etc/deploiement/kubeconfig
#
#   Dates seules, sans joindre le cluster :
#   ./check_k8s_kubeconfig.sh -k /etc/deploiement/kubeconfig -L
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_kubeconfig]=/usr/lib/nagios/plugins/check_k8s_kubeconfig.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

kubeconfig=""
contexte=""
seuil_warning=30
seuil_critical=7
locale=0
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte à vérifier (défaut : le contexte courant)
  -w  Jours avant expiration pour WARNING (défaut 30)
  -c  Jours avant expiration pour CRITICAL (défaut 7)
  -L  Ne pas se connecter au cluster
  -t  Délai de connexion en secondes (défaut 15)
AIDE
}

while getopts "k:K:w:c:Lt:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        L) locale=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq openssl base64 timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Kubeconfig"
etat=$OK
problemes=()
perfdata=""

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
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

options=()
if [[ -n "$kubeconfig" ]]; then
    [[ -r "$kubeconfig" ]] || { echo "UNKNOWN - ${prefixe} : ${kubeconfig} absent ou illisible par $(id -un)"; exit $UNKNOWN; }
    options+=(--kubeconfig "$kubeconfig")
fi
[[ -n "$contexte" ]] && options+=(--context "$contexte")
# --minify ne garde que le contexte utilisé, --flatten intègre les fichiers référencés
donnees=$(timeout "$delai" kubectl "${options[@]}" config view --raw --minify --flatten -o json 2>&1)
jq -e '.users | length > 0' <<< "$donnees" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : contexte illisible ($(grep . <<< "$donnees" | tail -1 | tr '|' '/' | cut -c1-140))"; exit $UNKNOWN; }
prefixe+=" $(jq -r '."current-context" // ""' <<< "$donnees")"
minimum=""; details=()

# Signale une échéance : nom, date en secondes
echeance() {
    local restant=$((($2 - $(date +%s)) / 86400))
    [[ -z "$minimum" || $restant -lt $minimum ]] && minimum=$restant
    details+=("$1 encore ${restant} j")
    if (( $2 <= $(date +%s) )); then signaler $CRITICAL "$1 expiré depuis le $(date -d "@$2" +%d/%m/%Y)"
    elif (( restant < seuil_critical )); then signaler $CRITICAL "$1 expire dans ${restant} j"
    elif (( restant < seuil_warning )); then signaler $WARNING "$1 expire dans ${restant} j"; fi
}
for element in "certificat client:.users[0].user.\"client-certificate-data\"" "autorité du cluster:.clusters[0].cluster.\"certificate-authority-data\""; do
    contenu=$(jq -r "${element#*:} // empty" <<< "$donnees")
    [[ -z "$contenu" ]] && continue
    fin=$(base64 -d <<< "$contenu" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null)
    fin=$(date -d "${fin#notAfter=}" +%s 2>/dev/null)
    if [[ -z "$fin" ]]; then signaler $CRITICAL "${element%%:*} illisible"; else echeance "${element%%:*}" "$fin"; fi
done
# Un jeton JWT porte sa date d'expiration dans sa deuxième partie, en base64 sans remplissage
fin=$(jq -r '.users[0].user.token // empty | split(".") | if length == 3 then .[1] | gsub("-"; "+") | gsub("_"; "/") else empty end' <<< "$donnees" 2>/dev/null)
if [[ -n "$fin" ]]; then
    while (( ${#fin} % 4 )); do fin+="="; done
    fin=$(base64 -d <<< "$fin" 2>/dev/null | jq -r '.exp // empty' 2>/dev/null)
    [[ -n "$fin" ]] && echeance "jeton" "${fin%.*}"
fi
if (( locale == 0 )); then
    reponse=$(timeout "$delai" kubectl "${options[@]}" auth whoami -o json 2>&1)
    if ! jq -e '.status.userInfo' <<< "$reponse" >/dev/null 2>&1; then
        reponse=$(grep . <<< "$reponse" | tail -1 | tr '|' '/' | cut -c1-140)
        case $reponse in
            *nauthorized*|*"must be logged in"*|*"provide credentials"*|*xpired*) signaler $CRITICAL "accès refusé par le cluster" ;;
            "") signaler $CRITICAL "cluster sans réponse en ${delai} s" ;;
            *) signaler $CRITICAL "connexion impossible (${reponse})" ;;
        esac
    else
        details+=("connecté comme $(jq -r '.status.userInfo.username' <<< "$reponse")")
    fi
fi
[[ -n "$minimum" ]] && perfdata="'jours_restants'=${minimum}j;${seuil_warning}:;${seuil_critical}: "
texte=$(printf '%s, ' "${details[@]}")
conclure "${texte%, }"
