#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_linkerd.sh
# Description : Supervise le maillage Linkerd : pods du plan de contrôle et
#               expiration des certificats d'identité, dont l'oubli coupe
#               toutes les communications du maillage
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_linkerd.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-w <n>] [-c <n>] [-A] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Par défaut, linkerd install crée une ancre de confiance et un certificat
# émetteur valables un an, que rien ne renouvelle. À leur expiration, tous les
# pods du maillage refusent de se parler, et les remplacer après coup impose de
# redémarrer chaque application.
#
# Droits de lecture du compte (RBAC) : deployments, configmaps, et le secret
# linkerd-identity-issuer (sauf avec -A) de l'espace de noms de Linkerd
#
# Contrôles :
#   - composant du plan de contrôle sans aucun pod prêt, ou réduit à zéro →
#     CRITICAL ; une partie seulement → WARNING
#   - ancre de confiance ou certificat émetteur : expiration dans moins de -w /
#     -c jours (défaut 60 / 15)
#   - si plusieurs ancres sont installées (rotation en cours), la plus durable
#     compte
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Compte sans accès aux secrets :
#   ./check_k8s_linkerd.sh -A
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_linkerd]=/usr/lib/nagios/plugins/check_k8s_linkerd.sh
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
espace="linkerd"
seuil_warning=60
seuil_critical=15
ancre_seule=0
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms de Linkerd (défaut linkerd)
  -w  Jours avant expiration pour WARNING (défaut 60)
  -c  Jours avant expiration pour CRITICAL (défaut 15)
  -A  Ne vérifier que l'ancre de confiance (pas de droit sur les secrets)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:w:c:At:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        A) ancre_seule=1 ;;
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
for outil in kubectl jq timeout openssl base64; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Linkerd"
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

lire_kube deploiements get deployments -n "$espace" -l linkerd.io/control-plane-component -o json
total=0; prets_total=0
while IFS="$SEP" read -r composant nombre prets; do
    [[ -z "$composant" ]] && continue
    total=$((total + nombre)); prets_total=$((prets_total + prets))
    if (( prets == 0 )); then signaler $CRITICAL "${composant} : aucun pod prêt"
    elif (( prets < nombre )); then signaler $WARNING "${composant} : ${prets} pod(s) prêt(s) sur ${nombre}"; fi
done < <(jq -r '.items[] | [.metadata.labels["linkerd.io/control-plane-component"], (.spec.replicas // 1), (.status.readyReplicas // 0)] | map(tostring) | join("\u001f")' <<< "$deploiements")
wait $! || lecture_ratee
[[ "$(jq '.items | length' <<< "$deploiements")" == "0" ]] && { echo "UNKNOWN - ${prefixe} : aucun composant du plan de contrôle dans ${espace}"; exit $UNKNOWN; }

# Jours restants du certificat le plus durable d'un fichier PEM lu sur l'entrée
jours_restants() {
    local bloc="" ligne fin meilleur=""
    while read -r ligne; do
        bloc+="${ligne}"$'\n'
        [[ "$ligne" == *"END CERTIFICATE"* ]] || continue
        fin=$(openssl x509 -noout -enddate <<< "$bloc" 2>/dev/null); bloc=""
        [[ -z "$fin" ]] && continue
        fin=$((($(date -d "${fin#notAfter=}" +%s) - $(date +%s)) / 86400))
        [[ -z "$meilleur" || $fin -gt $meilleur ]] && meilleur=$fin
    done
    echo "$meilleur"
}
details=""

# Juge une échéance : libellé, jours, nom de métrique
juger() {
    if [[ -z "$2" ]]; then signaler $UNKNOWN "$1 illisible"; return; fi
    if (( $2 < 0 )); then signaler $CRITICAL "$1 expiré, le maillage ne communique plus"
    elif (( $2 < seuil_critical )); then signaler $CRITICAL "$1 expire dans $2 j"
    elif (( $2 < seuil_warning )); then signaler $WARNING "$1 expire dans $2 j"; fi
    perfdata+="'$3'=$2j;${seuil_warning}:;${seuil_critical}: "
    details+=", $1 : $2 j"
}
lire_kube ancre get configmap linkerd-identity-trust-roots -n "$espace" -o json
juger "ancre de confiance" "$(jq -r '.data["ca-bundle.crt"] // empty' <<< "$ancre" | jours_restants)" jours_ancre
if (( ancre_seule == 0 )); then
    lire_kube emetteur get secret linkerd-identity-issuer -n "$espace" -o json
    juger "certificat émetteur" "$(jq -r '(.data["tls.crt"] // .data["crt.pem"]) // empty' <<< "$emetteur" | base64 -d 2>/dev/null | sed '/END CERTIFICATE/q' | jours_restants)" jours_emetteur
fi
mesure pods_prets "$prets_total"
conclure "${prets_total} pod(s) du plan de contrôle prêt(s)${details}"
