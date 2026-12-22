#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_pbs.sh
# Description : Contrôle les magasins d'un Proxmox Backup Server : espace, date
#               estimée de saturation, ramasse-miettes, vérification et groupes
#               sans sauvegarde récente
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_pbs.sh <ip> [-p <n>] [-H] [-k] [-s <valeur>] [-w <n>]
#               [-c <n>] [-a <n>] [-j <n>] [-v <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'élagage retire les sauvegardes de la liste, mais seul le ramasse-miettes
# libère la place : s'il échoue, le magasin se remplit alors que tout paraît en
# ordre. Et une sauvegarde jamais vérifiée peut contenir un bloc abîmé, partagé
# par toutes les suivantes.
#
# Contrôles :
#   - occupation ≥ -w / -c % (défaut 80 / 90) ; saturation prévue sous 14 jours
#     → WARNING
#   - dernier ramasse-miettes en échec, ou jamais passé → WARNING
#   - sauvegarde dont la vérification a échoué → CRITICAL
#   - groupe sans sauvegarde depuis -a heures (défaut 50) → WARNING, avec son
#     nom
#   - dernière sauvegarde vérifiée il y a plus de -v jours (défaut 35) →
#     WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/pbs_credentials.conf) :
# Jeton d'API avec le rôle Audit sur /, donné au compte ET au jeton :
#   PBS_JETON="sonde@pbs!centreon:<secret>"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_pbs.sh 192.0.2.10
#
#   Un seul magasin, sauvegardes hebdomadaires :
#   ./check_pbs.sh 192.0.2.10 -s machines -a 200
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_pbs.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8007
https=1
insecure=0
magasins=""
seuil_warning=80
seuil_critical=90
age=50
disparus=30
verification=35
fichier_creds="/etc/centreon/pbs_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur PBS (premier argument)
  -p  Port (défaut 8007)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -s  Magasins, séparés par des virgules (défaut : tous)
  -w  Occupation avant WARNING, en % (défaut 80)
  -c  Occupation avant CRITICAL, en % (défaut 90)
  -a  Âge de la dernière sauvegarde d'un groupe avant WARNING, en heures
      (défaut 50)
  -j  Ignorer les groupes sans sauvegarde depuis plus de tant de jours (défaut
      30)
  -v  Âge de la dernière vérification réussie avant WARNING, en jours (défaut
      35 ; 0 = ne pas contrôler)
  -C  Fichier d'identifiants (défaut /etc/centreon/pbs_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hks:w:c:a:j:v:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        s) magasins="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        a) age="$OPTARG" ;;
        j) disparus="$OPTARG" ;;
        v) verification="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port seuil_warning seuil_critical age disparus verification delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi
[[ -n "${PBS_JETON:-}" ]] || { echo "UNKNOWN - PBS_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="PBS ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Ajoute un en-tête HTTP à la configuration curl : le secret n'apparaît jamais
# dans la liste des processus
entete_curl() {
    local texte=${1//\\/\\\\}
    printf 'header = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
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

# Comme appel, mais exige une réponse JSON
appel_json() {
    appel "$@"
    jq -e 'type' <<< "${!2}" >/dev/null 2>&1 && return 0
    echo "UNKNOWN - ${prefixe} : réponse illisible sur ${1%%\?*} (JSON attendu)"
    exit $UNKNOWN
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING. Les CRITICAL passent en tête de la sortie, qui
# n'affiche que les dix premiers problèmes
signaler() {
    local -a gravites=(0 1 3 2)
    (( gravites[$1] > gravites[etat] )) && etat=$1
    if (( $1 == CRITICAL )); then
        problemes=("${problemes[@]:0:critiques_vus}" "$2" "${problemes[@]:critiques_vus}")
        critiques_vus=$((critiques_vus + 1))
    else
        problemes+=("$2")
    fi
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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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

entete_curl "Authorization: PBSAPIToken=${PBS_JETON}"

appel_json '/api2/json/status/datastore-usage' usage
total=0; groupes=0; anciens=0; pire=0; disparus_n=0; maintenant=$(date +%s)
while IFS="$SEP" read -r nom taille pris sature erreur; do
    [[ -z "$nom" ]] && continue
    [[ -n "$magasins" && ",${magasins}," != *",${nom},"* ]] && continue
    total=$((total + 1))
    [[ -n "$erreur" ]] && { signaler $CRITICAL "magasin ${nom} : ${erreur:0:100}"; continue; }
    part=$(( taille > 0 ? pris * 100 / taille : 0 )); (( part > pire )) && pire=$part
    comparer "$part" "$seuil_warning" "$seuil_critical" "magasin ${nom} occupé à ${part} %"
    (( sature > maintenant && sature < maintenant + 14 * 86400 )) && signaler $WARNING "magasin ${nom} plein dans $(( (sature - maintenant) / 86400 )) j à ce rythme"
    appel_json "/api2/json/admin/datastore/${nom}/snapshots" instantanes
    jq -e '.data | type == "array"' <<< "$instantanes" >/dev/null 2>&1 || { signaler $UNKNOWN "magasin ${nom} : liste des sauvegardes illisible"; continue; }
    IFS="$SEP" read -r abimees verifiee n < <(jq -r '[([.data[] | select(.verification.state == "failed")] | length), ([.data[] | select(.verification.state == "ok") | ."backup-time"] | max // 0), (.data | length)] | map(tostring) | join("\u001f")' <<< "$instantanes")
    wait $! || lecture_ratee
    (( abimees > 0 )) && signaler $CRITICAL "magasin ${nom} : ${abimees} sauvegarde(s) abîmée(s) d'après la vérification"
    if (( ${verification%.*} > 0 && n > 0 )); then
        if (( verifiee == 0 )); then signaler $WARNING "magasin ${nom} : aucune sauvegarde vérifiée"; else age_v=$(( (maintenant - verifiee) / 86400 )); comparer "$age_v" "$verification" "" "magasin ${nom} : dernière sauvegarde vérifiée vieille de ${age_v} j"; fi
    fi
    while IFS="$SEP" read -r groupe derniere; do
        [[ -z "$groupe" ]] && continue
        (( (maintenant - derniere) / 86400 > ${disparus%.*} )) && { disparus_n=$((disparus_n + 1)); continue; }
        groupes=$((groupes + 1)); age_h=$(( (maintenant - derniere) / 3600 ))
        LC_ALL=C awk -v a="$age_h" -v b="$age" 'BEGIN { exit !(a >= b) }' && { anciens=$((anciens + 1)); signaler $WARNING "${nom}/${groupe} : dernière sauvegarde il y a $(duree $((age_h * 3600)))"; }
    done < <(jq -r '.data | group_by([."backup-type", ."backup-id"])[] | [.[0]."backup-type" + "/" + .[0]."backup-id" + (if (.[0].comment // "") != "" then " (" + .[0].comment + ")" else "" end), (map(."backup-time") | max)] | map(tostring) | join("\u001f")' <<< "$instantanes")
    wait $! || lecture_ratee
done < <(jq -r '.data[] | [.store, (.total // 0), (.used // 0), (."estimated-full-date" // 0), (.error // "")] | map(tostring) | join("\u001f")' <<< "$usage")
wait $! || lecture_ratee
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun magasin visible${magasins:+ parmi ${magasins}} (rôle Audit à donner au compte et au jeton)"; exit $UNKNOWN; }
appel_json '/api2/json/admin/gc' menage
while IFS="$SEP" read -r nom situation; do
    [[ -z "$nom" ]] && continue
    [[ -n "$magasins" && ",${magasins}," != *",${nom},"* ]] && continue
    if [[ -z "$situation" ]]; then signaler $WARNING "magasin ${nom} : ramasse-miettes jamais passé"; elif [[ "$situation" != "OK" && "$situation" != WARNINGS* ]]; then signaler $WARNING "magasin ${nom} : ramasse-miettes en échec (${situation:0:80})"; fi
done < <(jq -r '.data[] | [.store, (."last-run-state" // "")] | join("\u001f")' <<< "$menage")
wait $! || lecture_ratee
mesure magasins "$total"
mesure occupation_maximale "$pire" "%" "$seuil_warning" "$seuil_critical"
mesure groupes "$groupes"
mesure groupes_en_retard "$anciens" "" 1
conclure "${total} magasin(s), occupation au plus de ${pire} %, ${groupes} groupe(s) à jour$( (( disparus_n > 0 )) && echo ", ${disparus_n} abandonné(s)")"
