#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_limites.sh
# Description : Recense les conteneurs Docker sans limite de mémoire ou sans
#               redémarrage automatique, et compare la mémoire promise à celle
#               de l'hôte
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_docker_limites.sh [-E <valeur>] [-w <n>] [-c <n>] [-R]
#               [-s <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Sans limite, un seul conteneur qui fuit fait intervenir le tueur de processus
# du noyau sur tout l'hôte, base de données comprise. Sans politique de
# redémarrage, un conteneur ne revient pas après la mise à jour de Docker ou le
# redémarrage de la machine.
#
# Droits : groupe docker, ou exécution par sudo
#
# Contrôles :
#   - conteneurs sans limite de mémoire, ou en politique « no » ≥ -w / -c
#     (défaut 1 / aucun)
#   - somme des limites ≥ -s % de la mémoire de l'hôte (défaut 150) → WARNING
#   - conteneurs supprimés à l'arrêt (--rm) : politique de redémarrage non
#     exigée
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Parc existant, redémarrage géré par systemd :
#   ./check_docker_limites.sh -R -w 5
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_docker_limites]=/usr/lib/nagios/plugins/check_docker_limites.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

exclusion=""
seuil_warning=1
seuil_critical=""
sans_redemarrage=0
surengagement=150
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -E  Expression régulière des conteneurs à ignorer
  -w  Conteneurs en écart avant WARNING (défaut 1)
  -c  Conteneurs en écart avant CRITICAL (facultatif)
  -R  Ne pas vérifier la politique de redémarrage
  -s  Somme des limites de mémoire avant WARNING, en % de la mémoire de l'hôte
      (défaut 150)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "E:w:c:Rs:t:h" opt; do
    case $opt in
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        R) sans_redemarrage=1 ;;
        s) surengagement="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical surengagement delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in docker jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Limites Docker"
etat=$OK
problemes=()
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Interroge le démon Docker et range la réponse dans la variable nommée $1 ;
# ensuite : arguments de docker. Appelée hors sous-shell pour que ses exit
# terminent la sonde
lire_docker() {
    local contenu_lu retour_lu
    contenu_lu=$(timeout "$delai" docker "${@:2}" 2>&1)
    retour_lu=$?
    if (( retour_lu == 0 )); then
        printf -v "$1" '%s' "$contenu_lu"
        return 0
    fi
    (( retour_lu == 124 )) && { echo "CRITICAL - ${prefixe} : démon Docker sans réponse en ${delai} s"; exit $CRITICAL; }
    contenu_lu=$(tail -1 <<< "$contenu_lu" | tr '|' '/' | cut -c1-160)
    case $contenu_lu in
        *"permission denied"*) echo "UNKNOWN - ${prefixe} : $(id -un) n'a pas accès au démon Docker (groupe docker ou sudo)"; exit $UNKNOWN ;;
        *"annot connect"*|*"failed to connect"*) echo "CRITICAL - ${prefixe} : démon Docker arrêté ou injoignable"; exit $CRITICAL ;;
    esac
    echo "UNKNOWN - ${prefixe} : docker $2 a échoué (${contenu_lu})"
    exit $UNKNOWN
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

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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

lire_docker identifiants ps -q --no-trunc
[[ -z "$identifiants" ]] && conclure "aucun conteneur en marche"
mapfile -t liste <<< "$identifiants"
lire_docker conteneurs inspect "${liste[@]}"
lire_docker memoire_hote info --format '{{.MemTotal}}'
IFS="$SEP" read -r total sans_limite noms_limite sans_relance noms_relance somme < <(jq -r --arg exclusion "$exclusion" '
    [.[] | {nom: (.Name | ltrimstr("/")), limite: .HostConfig.Memory, relance: (.HostConfig.RestartPolicy.Name // "no"), jetable: .HostConfig.AutoRemove} | select($exclusion == "" or (.nom | test($exclusion) | not))]
    | (map(select(.limite == 0))) as $a | (map(select((.relance == "no" or .relance == "") and (.jetable | not)))) as $b
    | [length, ($a | length), ($a | map(.nom) | sort | .[0:6] | join(", ")), ($b | length), ($b | map(.nom) | sort | .[0:6] | join(", ")), (map(.limite) | add // 0)] | map(tostring) | join("\u001f")' <<< "$conteneurs")
wait $! || lecture_ratee
comparer "$sans_limite" "$seuil_warning" "$seuil_critical" "${sans_limite} conteneur(s) sur ${total} sans limite de mémoire : ${noms_limite}"
(( sans_redemarrage == 0 )) && comparer "$sans_relance" "$seuil_warning" "$seuil_critical" "${sans_relance} conteneur(s) sans redémarrage automatique : ${noms_relance}"
promise=0
(( memoire_hote > 0 )) && promise=$((somme * 100 / memoire_hote))
comparer "$promise" "$surengagement" "" "limites de mémoire cumulées à ${promise} % de l'hôte ($(octets "$somme"))"
mesure conteneurs "$total"
mesure sans_limite_memoire "$sans_limite" "" "$seuil_warning" "$seuil_critical"
mesure sans_redemarrage "$sans_relance"
mesure memoire_promise "$promise" "%" "$surengagement"
conclure "${total} conteneur(s) limité(s) et redémarré(s) automatiquement, mémoire promise à ${promise} %"
