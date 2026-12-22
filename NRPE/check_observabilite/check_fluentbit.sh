#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_fluentbit.sh
# Description : Supervise un agent Fluent Bit : enregistrements abandonnés,
#               envois en échec et entrées suspendues par la limite de mémoire
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_fluentbit.sh <ip> [-p <n>] [-S] [-k] [-f <n>] [-w <n>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Fluent Bit réessaie un envoi, puis jette le bloc sans bruit une fois ses
# tentatives épuisées. Il suspend aussi une entrée qui dépasse Mem_Buf_Limit :
# les fichiers ne sont plus lus, et une rotation suffit à perdre leur contenu.
# Le serveur HTTP interne doit être actif (HTTP_Server On).
#
# Contrôles :
#   - injoignable → CRITICAL
#   - enregistrements abandonnés, ou tentatives épuisées, sur la fenêtre →
#     CRITICAL, par sortie
#   - erreurs d'envoi ≥ -w sur la fenêtre (défaut 10) → WARNING
#   - entrée suspendue par sa limite de mémoire → WARNING (exige
#     storage.metrics On)
#   - aucun enregistrement lu sur la fenêtre → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_fluentbit.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_fluentbit.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=2020
https=0
insecure=0
fenetre=15
erreurs=10
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Fluent Bit (premier argument)
  -p  Port (défaut 2020)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -f  Fenêtre d'observation des compteurs, en minutes (défaut 15)
  -w  Erreurs d'envoi par sortie avant WARNING, sur la fenêtre (défaut 10)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skf:w:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        f) fenetre="$OPTARG" ;;
        w) erreurs="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port fenetre erreurs delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Fluent Bit ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_fluentbit_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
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

appel_json "/api/v1/metrics" reponse
jq -e '.output | type == "object"' <<< "$reponse" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : métriques absentes, est-ce bien Fluent Bit ?"; exit $UNKNOWN; }
lus=0; envoyes=0; perdus=0; sorties=0
hausse_de lus "$(jq '[.input[].records] | add // 0' <<< "$reponse")"
lus=$hausse
while IFS="$SEP" read -r nom traites erreurs_envoi epuises abandonnes; do
    [[ -z "$nom" ]] && continue
    sorties=$((sorties + 1))
    hausse_de "traites_${nom}" "$traites"; envoyes=$((envoyes + hausse))
    hausse_de "epuises_${nom}" "$epuises"; nb_epuises=$hausse
    hausse_de "abandonnes_${nom}" "$abandonnes"; nb_abandonnes=$hausse
    hausse_de "erreurs_${nom}" "$erreurs_envoi"; nb_erreurs=$hausse
    perdus=$((perdus + nb_abandonnes))
    if (( nb_epuises > 0 || nb_abandonnes > 0 )); then
        signaler $CRITICAL "sortie ${nom} : ${nb_abandonnes} enregistrement(s) abandonné(s), ${nb_epuises} bloc(s) à bout de tentatives en ${fenetre} min"
    else
        comparer "$nb_erreurs" "$erreurs" "" "sortie ${nom} : ${nb_erreurs} erreur(s) d'envoi en ${fenetre} min"
    fi
done < <(jq -r '.output | to_entries[] | [.key, .value.proc_records // 0, .value.errors // 0, .value.retries_failed // 0, .value.dropped_records // 0] | map(tostring) | join("\u001f")' <<< "$reponse")
enregistrer
[[ -z "$premier_releve" ]] && (( lus == 0 )) && signaler $WARNING "aucun enregistrement lu en ${fenetre} min"

# 404 ou réponse vide : storage.metrics n'est pas activé
appel "/api/v1/storage" stockage "404 500"
while read -r nom; do
    [[ -n "$nom" ]] && signaler $WARNING "entrée ${nom} suspendue, limite de mémoire atteinte"
done < <(jq -r '.input_chunks // {} | to_entries[] | select(.value.status.overlimit == true) | .key' <<< "$stockage" 2>/dev/null)

mesure enregistrements_lus "$lus"
mesure enregistrements_envoyes "$envoyes"
mesure enregistrements_perdus "$perdus" "" "" 1
conclure "${sorties} sortie(s), ${lus} enregistrement(s) lu(s) et ${envoyes} envoyé(s) en ${fenetre} min, aucune perte"
