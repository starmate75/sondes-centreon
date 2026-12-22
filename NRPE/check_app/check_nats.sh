#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nats.sh
# Description : Supervise un serveur NATS : santé, clients trop lents
#               déconnectés, connexions et routes de la grappe
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_nats.sh <ip> [-p <n>] [-S] [-k] [-f <n>] [-w <n>]
#               [-c <n>] [-r <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# NATS protège le serveur, pas les messages : un abonné trop lent est
# déconnecté, et ce qui l'attendait est perdu. Hors JetStream, personne n'en
# est averti. Le port de supervision (http_port 8222) doit être ouvert dans la
# configuration.
#
# Contrôles :
#   - injoignable, ou /healthz en erreur → CRITICAL
#   - clients trop lents déconnectés sur la fenêtre → WARNING
#   - connexions ≥ -w / -c % du maximum (défaut 80 / 95)
#   - moins de -r serveurs reliés (facultatif) → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_nats.sh 192.0.2.10
#
#   Grappe de trois serveurs :
#   ./check_nats.sh 192.0.2.10 -r 2
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_nats.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8222
https=0
insecure=0
fenetre=15
connexions_warning=80
connexions_critical=95
routes=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur NATS (premier argument)
  -p  Port (défaut 8222)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -f  Fenêtre d'observation des clients lents, en minutes (défaut 15)
  -w  Connexions, en % du maximum, avant WARNING (défaut 80)
  -c  Connexions, en % du maximum, avant CRITICAL (défaut 95)
  -r  Nombre de serveurs auxquels celui-ci doit être relié (défaut 0 : pas de
      contrôle)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skf:w:c:r:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        f) fenetre="$OPTARG" ;;
        w) connexions_warning="$OPTARG" ;;
        c) connexions_critical="$OPTARG" ;;
        r) routes="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port fenetre connexions_warning connexions_critical routes delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="NATS ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_nats_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
premier_releve=""
[[ -s "$fichier_etat" ]] || premier_releve="premier relevé, hausses connues au prochain passage"

# Interroge une route et range le corps dans la variable nommée $2 ; code HTTP
# dans code_http. Appelée hors sous-shell pour que ses exit terminent la sonde.
# $3 : codes HTTP tolérés en plus de 200 ; ensuite : arguments curl
appel() {
    local contenu_appel retour_appel reste_appel=$((BUDGET - SECONDS))
    (( reste_appel < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    (( reste_appel > delai )) && reste_appel=$delai
    contenu_appel=$(curl -s -S --max-time "$reste_appel" "${options_curl[@]}" -w '\n%{http_code}' "${@:4}" "${base_url}$1" 2>&1)
    retour_appel=$?
    if (( retour_appel != 0 )); then
        echo "CRITICAL - ${prefixe} : injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $CRITICAL
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), authentification exigée"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, port, chemin ou version à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $CRITICAL ;;
    esac
}

# Comme appel, mais exige une réponse JSON
appel_json() {
    appel "$@"
    jq -e 'type' <<< "${!2}" >/dev/null 2>&1 && return 0
    echo "UNKNOWN - ${prefixe} : réponse illisible sur ${1%%\?*} (JSON attendu)"
    exit $UNKNOWN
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

appel "/healthz" sante "500 503"
[[ "$code_http" != "200" ]] && signaler $CRITICAL "en mauvaise santé ($(jq -r '.error // .status // "sans détail"' <<< "$sante" 2>/dev/null | cut -c1-120))"
appel_json "/varz" etat_serveur
IFS="$SEP" read -r version connexions maximum lents memoire abonnements < <(jq -r '[.version // "", .connections // 0, .max_connections // 0, .slow_consumers // 0, .mem // 0, .subscriptions // 0] | map(tostring) | join("\u001f")' <<< "$etat_serveur")
[[ -z "$version" ]] && { echo "UNKNOWN - ${prefixe} : /varz ne décrit pas un serveur NATS"; exit $UNKNOWN; }
hausse_de lents "$lents"
enregistrer
(( hausse > 0 )) && signaler $WARNING "${hausse} client(s) trop lent(s) déconnecté(s) en ${fenetre} min, messages perdus"
taux=0
(( maximum > 0 )) && taux=$((connexions * 100 / maximum))
comparer "$taux" "$connexions_warning" "$connexions_critical" "${connexions} connexions sur ${maximum} (${taux} %)"
texte=""
if (( ${routes%.*} > 0 )); then
    appel_json "/routez" liaisons
    # Plusieurs routes par serveur voisin depuis NATS 2.10 : compter les voisins
    voisins=$(jq '[.routes[]?.remote_id] | unique | length' <<< "$liaisons")
    (( voisins < ${routes%.*} )) && signaler $CRITICAL "relié à ${voisins} serveur(s), ${routes} attendu(s)"
    mesure serveurs_relies "$voisins"
    texte=", relié à ${voisins} serveur(s)"
fi
mesure connexions "$connexions" "" "$((maximum * ${connexions_warning%.*} / 100))" "$((maximum * ${connexions_critical%.*} / 100))"
mesure clients_lents "$hausse" "" 1
mesure memoire "$memoire" B
mesure abonnements "$abonnements"
conclure "version ${version}, ${connexions} connexion(s), ${abonnements} abonnement(s)${texte}"
