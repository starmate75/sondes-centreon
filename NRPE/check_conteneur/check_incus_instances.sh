#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_incus_instances.sh
# Description : Surveille les conteneurs et machines virtuelles Incus ou LXD :
#               instance en erreur, arrêtée alors qu'elle doit démarrer seule,
#               ou proche de sa limite de mémoire
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_incus_instances.sh [-e <valeur>] [-E <valeur>] [-w <n>]
#               [-c <n>] [-o <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Tous les projets sont lus. Une instance marquée boot.autostart=true est
# censée tourner : arrêtée, elle est signalée sans qu'il soit besoin de la
# nommer.
#
# Droits : groupe incus-admin (lxd pour LXD), ou exécution par sudo.
#
# Contrôles :
#   - instance en erreur → CRITICAL ; figée (Frozen) → WARNING
#   - instance arrêtée avec démarrage automatique, ou exigée par -e → CRITICAL
#     ; exigée et absente → CRITICAL
#   - mémoire utilisée ≥ -w / -c de limits.memory (défaut 90 % / aucun)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Une instance vitale :
#   ./check_incus_instances.sh -e passerelle
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_incus_instances]=/usr/lib/nagios/plugins/check_incus_instances.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

exigees=""
exclusion=""
memoire_warning=90
memoire_critical=""
client=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -e  Instances qui doivent tourner, séparées par des virgules
  -E  Expression régulière des instances à ignorer, « projet/instance »
  -w  Mémoire d'une instance avant WARNING, en % de sa limite (défaut 90)
  -c  Mémoire d'une instance avant CRITICAL, en % de sa limite (facultatif)
  -o  Commande à utiliser : incus ou lxc (défaut : la première trouvée)
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "e:E:w:c:o:t:h" opt; do
    case $opt in
        e) exigees="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) memoire_warning="$OPTARG" ;;
        c) memoire_critical="$OPTARG" ;;
        o) client="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in memoire_warning memoire_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Instances Incus"
etat=$OK
problemes=()
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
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

if [[ -z "$client" ]]; then command -v incus >/dev/null 2>&1 && client=incus || client=lxc; fi
command -v "$client" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : ni incus ni lxc sur cette machine"; exit $UNKNOWN; }
donnees=$(timeout "$delai" "$client" list --all-projects --format json 2>&1)
if ! jq -e 'type == "array"' <<< "$donnees" >/dev/null 2>&1; then
    donnees=$(tail -1 <<< "$donnees" | tr '|' '/' | cut -c1-140)
    grep -qiE 'permission|forbidden|not authorized|required permissions' <<< "$donnees" && { echo "UNKNOWN - ${prefixe} : $(id -un) n'a pas accès au démon (${donnees})"; exit $UNKNOWN; }
    echo "CRITICAL - ${prefixe} : démon injoignable (${donnees:-délai de ${delai} s dépassé})"; exit $CRITICAL
fi
total=0; en_marche=0; presentes=" "
while IFS="$SEP" read -r nom statut auto part; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); presentes+="${nom#*/} ${nom} "
    exigee=$auto
    [[ ",${exigees}," == *",${nom#*/},"* || ",${exigees}," == *",${nom},"* ]] && exigee="true"
    case $statut in
        running|ready)
            en_marche=$((en_marche + 1))
            [[ -n "$part" ]] && comparer "$part" "$memoire_warning" "$memoire_critical" "${nom} : mémoire à ${part} % de sa limite" ;;
        error) signaler $CRITICAL "${nom} en erreur" ;;
        frozen) signaler $WARNING "${nom} figée" ;;
        stopped) [[ "$exigee" == "true" ]] && signaler $CRITICAL "${nom} arrêtée alors qu'elle doit tourner" ;;
        *) signaler $WARNING "${nom} : ${statut}" ;;
    esac
done < <(jq -r '
    def octets: (capture("^(?<v>[0-9.]+)(?<u>[a-zA-Z]*)$") | (.v | tonumber) * ({"": 1, "B": 1, "kB": 1e3, "MB": 1e6, "GB": 1e9, "TB": 1e12, "KiB": 1024, "MiB": 1048576, "GiB": 1073741824, "TiB": 1099511627776}[.u] // 0)) // 0;
    .[] | (.expanded_config // .config // {}) as $c | (($c["limits.memory"] // "") | octets) as $limite | (.state.memory.usage // 0) as $usage
    | [((.project // "default") + "/" + .name), (.status | ascii_downcase), ($c["boot.autostart"] == "true"), (if $limite > 0 and $usage > 0 then ($usage * 100 / $limite | floor) else "" end)]
    | map(tostring) | join("\u001f")' <<< "$donnees")
wait $! || lecture_ratee
IFS=',' read -r -a liste <<< "$exigees"
for nom in "${liste[@]}"; do
    [[ "$presentes" == *" ${nom} "* ]] || signaler $CRITICAL "instance ${nom} absente"
done
mesure instances "$total"
mesure instances_en_marche "$en_marche"
conclure "${total} instance(s) dont ${en_marche} en marche"
