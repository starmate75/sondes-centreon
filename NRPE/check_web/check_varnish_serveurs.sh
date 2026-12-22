#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_varnish_serveurs.sh
# Description : Contrôle les serveurs d'origine d'un cache Varnish : serveur
#               déclaré malade par sa sonde ou mis à l'écart à la main
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_varnish_serveurs.sh [-S] [-n <valeur>] [-x <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Tant que le cache est chaud, Varnish masque la panne du serveur d'origine :
# les pages connues passent encore, les autres échouent. Un serveur mis à
# l'écart pour une maintenance (sick) et jamais rétabli ne se voit pas
# davantage.
#
# Avec -S, autoriser la commande : centreon-engine ALL=(root) NOPASSWD:
# /usr/bin/varnishadm
#
# Contrôles :
#   - varnishd injoignable → CRITICAL ; secret illisible → UNKNOWN
#   - tous les serveurs malades → CRITICAL ; une partie → WARNING
#   - serveur mis à l'écart à la main → WARNING
#   - serveur sans sonde (probe) → signalé dans le texte
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_varnish_serveurs]=/usr/lib/nagios/plugins/check_varnish_serveurs.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

sudo=0
instance=""
exclusion=""
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -S  Lancer varnishadm par sudo
  -n  Nom de l'instance Varnish (option -n de varnishd)
  -x  Expression régulière des serveurs à ignorer
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

while getopts "Sn:x:t:h" opt; do
    case $opt in
        S) sudo=1 ;;
        n) instance="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in varnishadm jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Varnish serveurs"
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

commande=(timeout "$delai")
(( sudo == 1 )) && commande+=(sudo -n)
commande+=(varnishadm)
[[ -n "$instance" ]] && commande+=(-n "$instance")
sortie=$("${commande[@]}" backend.list -j 2>&1)
if ! jq -e 'type == "array"' <<< "$sortie" >/dev/null 2>&1; then
    case $sortie in
        *ermission*|*"assword is required"*|*ecret*|*"uthentication"*) echo "UNKNOWN - ${prefixe} : accès refusé, essayer l'option -S"; exit $UNKNOWN ;;
        *"nknown request"*|*"Too many"*) echo "UNKNOWN - ${prefixe} : backend.list -j absent, Varnish 6.1 ou supérieur attendu"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : varnishd injoignable ($(head -1 <<< "$sortie" | tr '|' '/' | cut -c1-120))"; exit $CRITICAL ;;
    esac
fi
total=0; sains=0; sans_sonde=0; malades=""
while IFS="$SEP" read -r nom consigne sante reussis essais; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    if [[ "$consigne" == "sick" ]]; then signaler $WARNING "serveur ${nom} mis à l'écart à la main"; continue; fi
    if [[ "$sante" == "sick" && "$consigne" != "healthy" ]]; then malades+="${malades:+, }${nom} (${reussis}/${essais} essais réussis)"; continue; fi
    sains=$((sains + 1))
    (( essais == 0 )) && sans_sonde=$((sans_sonde + 1))
done < <(jq -r '.[3] // {} | to_entries[] | select(.value.type == "backend") | [.key, .value.admin_health,
    (.value.probe_message | if type == "array" then .[2], .[0], .[1] else ., 0, 0 end)] | map(tostring) | join("\u001f")' <<< "$sortie")
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun serveur d'origine dans la configuration active"; exit $UNKNOWN; }
if [[ -n "$malades" ]]; then
    niveau=$WARNING
    (( sains == 0 )) && niveau=$CRITICAL
    signaler "$niveau" "serveur(s) malade(s) : ${malades}"
fi
(( sains == 0 && ${#malades} == 0 )) && signaler $CRITICAL "plus aucun serveur en service"
mesure serveurs "$total"
mesure serveurs_en_service "$sains"
texte=""
(( sans_sonde > 0 )) && texte=", ${sans_sonde} sans sonde de santé"
conclure "${sains} serveur(s) en service sur ${total}${texte}"
