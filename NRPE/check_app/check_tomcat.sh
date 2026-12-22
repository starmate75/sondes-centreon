#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_tomcat.sh
# Description : Supervise un serveur Apache Tomcat par sa page d'état : fils
#               d'exécution de chaque connecteur, mémoire Java et requêtes en
#               erreur
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_tomcat.sh <ip> [-p <n>] [-S] [-k] [-f <n>] [-w <n>]
#               [-c <n>] [-m <n>] [-e <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand tous les fils d'un connecteur attendent une base ou un service lent,
# Tomcat accepte encore les connexions et ne répond plus : le port reste
# ouvert, le site paraît figé. L'application manager doit être déployée et son
# RemoteAddrValve doit autoriser le poller.
#
# Contrôles :
#   - injoignable → CRITICAL
#   - fils occupés d'un connecteur ≥ -w / -c % de maxThreads (défaut 75 / 90)
#   - mémoire Java ≥ -m % du maximum (défaut 90) → WARNING
#   - requêtes en erreur sur la fenêtre ≥ -e (facultatif) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/tomcat_credentials.conf) :
# Rôle manager-status dans tomcat-users.xml :
#   TOMCAT_USER="..."
#   TOMCAT_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_tomcat.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_tomcat.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8080
https=0
insecure=0
fenetre=15
fils_warning=75
fils_critical=90
memoire_warning=90
erreurs_warning=""
fichier_creds="/etc/centreon/tomcat_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Tomcat (premier argument)
  -p  Port (défaut 8080)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -f  Fenêtre d'observation des erreurs, en minutes (défaut 15)
  -w  Fils occupés d'un connecteur avant WARNING, en % (défaut 75)
  -c  Fils occupés d'un connecteur avant CRITICAL, en % (défaut 90)
  -m  Mémoire Java avant WARNING, en % du maximum (défaut 90)
  -e  Requêtes en erreur sur la fenêtre avant WARNING (facultatif)
  -C  Fichier d'identifiants (défaut /etc/centreon/tomcat_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skf:w:c:m:e:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        f) fenetre="$OPTARG" ;;
        w) fils_warning="$OPTARG" ;;
        c) fils_critical="$OPTARG" ;;
        m) memoire_warning="$OPTARG" ;;
        e) erreurs_warning="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port fenetre fils_warning fils_critical memoire_warning erreurs_warning delai; do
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
for variable in TOMCAT_USER TOMCAT_PASS; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Tomcat ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_tomcat_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
premier_releve=""
[[ -s "$fichier_etat" ]] || premier_releve="premier relevé, hausses connues au prochain passage"

# Ajoute un compte et son mot de passe à la configuration curl : le secret
# n'apparaît jamais dans la liste des processus
compte_curl() {
    local texte="$1:$2"
    texte=${texte//\\/\\\\}
    printf 'user = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
}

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

compte_curl "$TOMCAT_USER" "$TOMCAT_PASS"

appel "/manager/status?XML=true" reponse
[[ "$reponse" == *"<connector"* ]] || { echo "UNKNOWN - ${prefixe} : /manager/status ne renvoie pas l'état en XML"; exit $UNKNOWN; }
IFS="$SEP" read -r libre alloue maximum < <(grep -oE '<memory [^>]*>' <<< "$reponse" | head -1 | sed -E "s/.*free=['\"]([0-9]+)['\"].*total=['\"]([0-9]+)['\"].*max=['\"](-?[0-9]+)['\"].*/\1${SEP}\2${SEP}\3/")
connecteurs=0; pire=0; occupes_total=0; requetes=0; erreurs=0
while IFS="$SEP" read -r nom maxi occupes nb_requetes nb_erreurs; do
    [[ -z "$nom" ]] && continue
    connecteurs=$((connecteurs + 1)); occupes_total=$((occupes_total + occupes))
    hausse_de "requetes_${nom}" "$nb_requetes"; requetes=$((requetes + hausse))
    hausse_de "erreurs_${nom}" "$nb_erreurs"; erreurs=$((erreurs + hausse))
    # maxThreads négatif : exécuteur partagé, sans limite propre
    (( maxi > 0 )) || continue
    taux=$((occupes * 100 / maxi))
    (( taux > pire )) && pire=$taux
    comparer "$taux" "$fils_warning" "$fils_critical" "connecteur ${nom} : ${occupes} fils occupés sur ${maxi} (${taux} %)"
done < <(sed 's/<connector /\n&/g' <<< "$reponse" | awk -v sep="$SEP" '
    function attribut(n,   v) { if (!match($0, " " n "=.-?[0-9]+")) return 0; v = substr($0, RSTART, RLENGTH); sub(/^.*=./, "", v); return v }
    /^<connector / { nom = $0; sub(/^<connector name=./, "", nom); sub(/.>.*/, "", nom); gsub(/&quot;|"|\047/, "", nom)
        print nom sep attribut("maxThreads") sep attribut("currentThreadsBusy") sep attribut("requestCount") sep attribut("errorCount") }')
enregistrer
taux_memoire=0
(( ${maximum:-0} > 0 )) && taux_memoire=$(( (alloue - libre) * 100 / maximum ))
comparer "$taux_memoire" "$memoire_warning" "" "mémoire Java à ${taux_memoire} %"
comparer "$erreurs" "$erreurs_warning" "" "${erreurs} requête(s) en erreur en ${fenetre} min"
mesure fils_occupes "$pire" % "$fils_warning" "$fils_critical"
mesure memoire "$taux_memoire" % "$memoire_warning"
mesure requetes "$requetes"
mesure requetes_en_erreur "$erreurs" "" "$erreurs_warning"
conclure "${connecteurs} connecteur(s), ${occupes_total} fil(s) occupé(s) (${pire} % au plus), mémoire Java à ${taux_memoire} %"
