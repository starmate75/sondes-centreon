#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_podman_quadlet.sh
# Description : Surveille les conteneurs Podman déclarés en Quadlet (fichiers
#               .container, .pod, .kube…) : unité systemd jamais générée,
#               arrêtée, en échec ou qui redémarre en boucle
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_podman_quadlet.sh [-d <valeur>] [-U <valeur>]
#               [-E <valeur>] [-r <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une faute de frappe dans un fichier Quadlet ne produit aucune erreur au
# démarrage : le générateur ignore le fichier, l'unité n'existe pas, et
# systemctl --failed reste vide. La sonde part donc des fichiers, pas des
# unités.
#
# Avec -U, le compte doit avoir une session persistante (loginctl
# enable-linger), et la sonde s'exécuter sous root : ses fichiers sont cherchés
# dans ~/.config/containers/systemd si -d n'est pas donné.
#
# Contrôles :
#   - fichier sans unité générée → CRITICAL, avec l'erreur du générateur
#   - unité en échec ou arrêtée → CRITICAL ; volume, réseau, image et build :
#     seul l'échec compte
#   - conteneur lancé par une minuterie (.timer du même nom) : seul l'échec
#     compte
#   - unité redémarrée au moins -r fois (défaut 5) → WARNING
#   - aucun fichier → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Conteneurs d'un compte de service :
#   ./check_podman_quadlet.sh -U applis
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_podman_quadlet]=/usr/lib/nagios/plugins/check_podman_quadlet.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

repertoires="/etc/containers/systemd"
utilisateur=""
exclusion=""
relances=5
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Répertoires des fichiers Quadlet, séparés par des virgules (défaut
      /etc/containers/systemd)
  -U  Compte sans privilège qui porte les conteneurs (défaut : services du
      système)
  -E  Expression régulière des unités à ignorer
  -r  Redémarrages d'une unité avant WARNING (défaut 5)
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

while getopts "d:U:E:r:t:h" opt; do
    case $opt in
        d) repertoires="$OPTARG" ;;
        U) utilisateur="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        r) relances="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in relances delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in systemctl timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Quadlet"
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

commande=(systemctl)
if [[ -n "$utilisateur" ]]; then
    numero=$(id -u "$utilisateur" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : compte ${utilisateur} inconnu"; exit $UNKNOWN; }
    [[ -d "/run/user/${numero}" ]] || { echo "CRITICAL - ${prefixe} : aucune session pour ${utilisateur}, ses conteneurs sont arrêtés (loginctl enable-linger)"; exit $CRITICAL; }
    commande=(systemctl --user)
    [[ "$(id -u)" == "$numero" ]] || commande=(systemctl --user --machine "${utilisateur}@.host")
    [[ "$repertoires" == "/etc/containers/systemd" ]] && repertoires="$(getent passwd "$utilisateur" | cut -d: -f6)/.config/containers/systemd,/etc/containers/systemd/users/${numero},/etc/containers/systemd/users"
fi
IFS=',' read -r -a liste <<< "$repertoires"
[[ -n "$utilisateur" || -r "${liste[0]}" ]] || { echo "UNKNOWN - ${prefixe} : ${liste[0]} absent ou illisible par $(id -un)"; exit $UNKNOWN; }
total=0; en_marche=0
while IFS= read -r fichier; do
    [[ -z "$fichier" ]] && continue
    nom=${fichier##*/}; genre=${nom##*.}; racine=${nom%.*}
    # Nom imposé par Quadlet, sauf ServiceName= dans le fichier
    case $genre in container|kube) unite=$racine ;; *) unite="${racine}-${genre}" ;; esac
    impose=$(sed -n 's/^ServiceName=//p' "$fichier" 2>/dev/null | tail -1)
    unite="${impose:-$unite}.service"
    # Un modèle (nom@.container) n'a pas d'unité propre, seules ses instances en ont
    [[ "$racine" == *@ ]] && continue
    [[ -n "$exclusion" && "$unite" =~ $exclusion ]] && continue
    total=$((total + 1))
    proprietes=$(timeout "$delai" "${commande[@]}" show "$unite" -p LoadState,ActiveState,SubState,NRestarts,Result 2>&1) || { echo "UNKNOWN - ${prefixe} : systemd illisible ($(head -1 <<< "$proprietes" | cut -c1-120))"; exit $UNKNOWN; }
    charge=$(sed -n 's/^LoadState=//p' <<< "$proprietes"); activite=$(sed -n 's/^ActiveState=//p' <<< "$proprietes")
    resultat=$(sed -n 's/^Result=//p' <<< "$proprietes"); nombre=$(sed -n 's/^NRestarts=//p' <<< "$proprietes")
    if [[ "$charge" == "not-found" ]]; then
        generateur=/usr/lib/systemd/system-generators/podman-system-generator; erreur=""
        [[ -x "$generateur" && -z "$utilisateur" ]] && erreur=$(timeout "$delai" "$generateur" --dryrun 2>&1 >/dev/null | grep -F "$nom" | grep -iE 'error|unsupported|converting|invalid' | tail -1 | sed 's/^quadlet-generator\[[0-9]*\]: //' | cut -c1-160)
        signaler $CRITICAL "${nom} : aucune unité générée (${erreur:-fichier refusé, ou systemctl daemon-reload oublié})"; continue
    fi
    [[ "$activite" == "active" ]] && en_marche=$((en_marche + 1))
    if [[ "$activite" == "failed" ]]; then signaler $CRITICAL "${unite} en échec (${resultat})"; continue; fi
    if [[ "$activite" == "activating" && "$(sed -n 's/^SubState=//p' <<< "$proprietes")" == "auto-restart" ]]; then signaler $CRITICAL "${unite} plante et redémarre en boucle (${resultat})"; continue; fi
    if [[ "$activite" == "inactive" && "$genre" =~ ^(container|pod|kube)$ ]]; then
        "${commande[@]}" cat "${unite%.service}.timer" >/dev/null 2>&1 || signaler $CRITICAL "${unite} arrêtée"
    fi
    comparer "${nombre:-0}" "$relances" "" "${unite} redémarrée ${nombre} fois"
done < <(find "${liste[@]}" -maxdepth 2 -type f \( -name '*.container' -o -name '*.pod' -o -name '*.kube' -o -name '*.volume' -o -name '*.network' -o -name '*.image' -o -name '*.build' \) 2>/dev/null | sort -u)
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun fichier Quadlet dans ${repertoires}"; exit $UNKNOWN; }
mesure unites "$total"
mesure unites_actives "$en_marche"
mesure anomalies "${#problemes[@]}" "" 1
conclure "${total} fichier(s) Quadlet, ${en_marche} unité(s) active(s)"
