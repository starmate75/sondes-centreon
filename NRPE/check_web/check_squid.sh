#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_squid.sh
# Description : Supervise un mandataire Squid : page réellement demandée à
#               travers lui, descripteurs, taux de cache et requêtes en erreur
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_squid.sh <ip> [-p <n>] [-S] [-k] [-u <valeur>] [-f <n>]
#               [-e <n>] [-E <n>] [-w <n>] [-c <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Squid répond sur son port même quand plus rien ne sort : DNS muet, passerelle
# coupée. L'option -u demande une vraie page. À court de descripteurs, il cesse
# d'accepter les connexions, avec un simple avertissement dans cache.log.
#
# Les compteurs viennent du gestionnaire de cache, réservé à la machine locale
# par défaut. Pour un poller distant : acl poller src <adresse>, puis
# http_access allow poller manager avant http_access deny manager.
#
# Contrôles :
#   - injoignable, ou page demandée (-u) en échec → CRITICAL
#   - descripteurs occupés ≥ -w / -c % (défaut 75 / 90)
#   - requêtes en erreur sur la fenêtre ≥ -e / -E % (défaut 5 / 20, à partir de
#     20 requêtes)
#
# Fichier d'identifiants (-C, défaut /etc/centreon/squid_credentials.conf ;
# facultatif) :
# Compte du mandataire, pour la page demandée avec -u :
#   SQUID_USER="..."
#   SQUID_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_squid.sh 192.0.2.10
#
#   Page demandée à travers le mandataire :
#   ./check_squid.sh 192.0.2.10 -u http://exemple.fr/
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_squid.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=3128
https=0
insecure=0
url=""
fenetre=15
erreurs_warning=5
erreurs_critical=20
descripteurs_warning=75
descripteurs_critical=90
fichier_creds="/etc/centreon/squid_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Squid (premier argument)
  -p  Port (défaut 3128)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -u  Page à demander à travers le mandataire (facultatif ; prouve que la
      sortie fonctionne)
  -f  Fenêtre d'observation des erreurs, en minutes (défaut 15)
  -e  Requêtes en erreur sur la fenêtre, en % du total, avant WARNING (défaut
      5)
  -E  Requêtes en erreur sur la fenêtre, en % du total, avant CRITICAL (défaut
      20)
  -w  Descripteurs occupés avant WARNING, en % (défaut 75)
  -c  Descripteurs occupés avant CRITICAL, en % (défaut 90)
  -C  Fichier d'identifiants (défaut /etc/centreon/squid_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Sku:f:e:E:w:c:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        u) url="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        e) erreurs_warning="$OPTARG" ;;
        E) erreurs_critical="$OPTARG" ;;
        w) descripteurs_warning="$OPTARG" ;;
        c) descripteurs_critical="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port fenetre erreurs_warning erreurs_critical descripteurs_warning descripteurs_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Squid ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_squid_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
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
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), identifiants à vérifier"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, port, chemin ou version à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $CRITICAL ;;
    esac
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

appel "/squid-internal-mgr/info" infos
appel "/squid-internal-mgr/counters" compteurs
version=$(sed -n 's/^Squid Object Cache: Version //p' <<< "$infos")
maximum=$(awk -F: '/Maximum number of file descriptors/ { print $2 + 0 }' <<< "$infos")
ouverts=$(awk -F: '/Number of file desc currently in use/ { print $2 + 0 }' <<< "$infos")
cache=$(awk '/^[ \t]*Hits as % of all requests/ { sub(/.*60min: */, ""); print int($0); exit }' <<< "$infos")
[[ -z "$version" || -z "$maximum" ]] && { echo "UNKNOWN - ${prefixe} : la réponse n'est pas celle du gestionnaire de cache"; exit $UNKNOWN; }
hausse_de requetes "$(awk '$1 == "client_http.requests" { print $3 }' <<< "$compteurs")"; requetes=$hausse
hausse_de erreurs "$(awk '$1 == "client_http.errors" { print $3 }' <<< "$compteurs")"; erreurs=$hausse
enregistrer
taux=0
(( maximum > 0 )) && taux=$((ouverts * 100 / maximum))
comparer "$taux" "$descripteurs_warning" "$descripteurs_critical" "${ouverts} descripteurs occupés sur ${maximum} (${taux} %)"
taux_erreurs=0
if (( requetes >= 20 )); then
    taux_erreurs=$((erreurs * 100 / requetes))
    comparer "$taux_erreurs" "$erreurs_warning" "$erreurs_critical" "${erreurs} requêtes en erreur sur ${requetes} en ${fenetre} min (${taux_erreurs} %)"
fi
texte=""
if [[ -n "$url" ]]; then
    [[ -n "${SQUID_USER:-}" ]] && printf 'proxy-user = "%s:%s"\n' "${SQUID_USER//\"/\\\"}" "${SQUID_PASS//\"/\\\"}" >> "$config_curl"
    mesures=$(curl -s -S --max-time "$delai" "${options_curl[@]}" -x "$base_url" -o /dev/null -w '%{http_code} %{time_total}' "$url" 2>&1)
    if [[ "$mesures" =~ ^([0-9]{3})\ ([0-9.]+)$ && "${BASH_REMATCH[1]}" != "000" ]]; then
        code_page=${BASH_REMATCH[1]}
        temps=$(LC_ALL=C awk -v t="${BASH_REMATCH[2]}" 'BEGIN { printf "%.0f", t * 1000 }')
        if [[ "$code_page" == "407" ]]; then signaler $UNKNOWN "compte refusé par le mandataire (HTTP 407)"
        elif (( code_page >= 400 )); then signaler $CRITICAL "page ${url} en échec à travers le mandataire (HTTP ${code_page})"; fi
        mesure temps_page "$temps" ms
        texte=", page obtenue en ${temps} ms"
    else
        signaler $CRITICAL "page ${url} inaccessible à travers le mandataire ($(grep -m1 '^curl: (' <<< "$mesures" | sed 's/^curl: ([0-9]*) //' | cut -c1-120))"
    fi
fi
mesure descripteurs "$taux" % "$descripteurs_warning" "$descripteurs_critical"
mesure requetes "$requetes"
mesure requetes_en_erreur "$taux_erreurs" % "$erreurs_warning" "$erreurs_critical"
mesure taux_de_cache "${cache:-0}" %
conclure "version ${version}, ${requetes} requête(s) en ${fenetre} min, ${cache:-0} % servies par le cache, descripteurs à ${taux} %${texte}"
