#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bgp_prefixe.sh
# Description : Vérifie de l'extérieur l'annonce BGP d'un préfixe : visibilité
#               dans le monde, système autonome d'origine et validité RPKI,
#               d'après les collecteurs du RIPE NCC
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_bgp_prefixe.sh <prefixe> [-u <valeur>] [-x <valeur>]
#               [-o <valeur>] [-w <n>] [-c <n>] [-R] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un préfixe détourné par un autre opérateur, ou retiré par erreur, ne se voit
# pas depuis son propre réseau : tout y fonctionne. Ici, ce sont des centaines
# de routeurs répartis dans le monde qui répondent.
#
# Un ROA oublié lors d'un changement d'opérateur rend l'annonce « invalid » :
# les grands réseaux la rejettent aussitôt.
#
# Contrôles :
#   - préfixe vu par personne → CRITICAL ; part des collecteurs < -w / -c
#     (défaut 90 / 50 %)
#   - AS d'origine absent de -o → CRITICAL : détournement possible
#   - état RPKI invalide → CRITICAL ; aucun ROA → signalé dans la sortie
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_bgp_prefixe.sh 192.0.2.0/24
#
#   Avec l'AS attendu :
#   ./check_bgp_prefixe.sh 1.1.1.0/24 -o 13335
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bgp_prefixe.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://stat.ripe.net"
relais=""
origine=""
visibilite_warning=90
visibilite_critical=50
sans_rpki=0
delai=25

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <prefixe> [options]

  <prefixe>  Préfixe annoncé, IPv4 ou IPv6 (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut https://stat.ripe.net)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -o  Numéros d'AS attendus, séparés par des virgules, par exemple 64500
      (recommandé)
  -w  Part des collecteurs voyant le préfixe avant WARNING, en % (défaut 90)
  -c  Même part avant CRITICAL, en % (défaut 50)
  -R  Ne pas contrôler le RPKI
  -t  Délai maximum par requête en secondes (défaut 25)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:o:w:c:Rt:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        o) origine="$OPTARG" ;;
        w) visibilite_warning="$OPTARG" ;;
        c) visibilite_critical="$OPTARG" ;;
        R) sans_rpki=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Préfixe annoncé : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<prefixe> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in visibilite_warning visibilite_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="BGP ${hote}"
options_curl=(-L --compressed --max-redirs 3 -A "sonde-supervision")
[[ -n "$relais" ]] && options_curl+=(--proxy "$relais")
etat=$OK
problemes=(); critiques_vus=0
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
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
        echo "UNKNOWN - ${prefixe} : source injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $UNKNOWN
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    # Une page d'erreur HTML n'apprend rien : seul son titre est gardé
    if [[ "$contenu_appel" == *"<html"* ]]; then contenu_appel=$(tr '\n' ' ' <<< "$contenu_appel" | sed -n 's:.*<title>\([^<]*\)</title>.*:\1:p'); fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403|429) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), quota de la source épuisé ou accès fermé"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, argument ou droits à vérifier"; exit $UNKNOWN ;;
        *) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $UNKNOWN ;;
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

[[ "$hote" =~ ^[0-9a-fA-F.:]+/[0-9]+$ ]] || { echo "UNKNOWN - Préfixe invalide : ${hote}"; exit $UNKNOWN; }
appel_json "/data/looking-glass/data.json?resource=${hote}&sourceapp=sonde" vues
appel_json "/data/routing-status/data.json?resource=${hote}&sourceapp=sonde" historique
IFS="$SEP" read -r voisins visible reference < <(jq -rn --arg p "$hote" 'input as $v | input as $h
    | ([$v.data.rrcs[].peers[] | select((.prefix | ascii_downcase) == ($p | ascii_downcase)) | .peer] | unique | length) as $n
    | (if ($p | test(":")) then $h.data.visibility.v6 else $h.data.visibility.v4 end) as $r
    | [$n, ($r.ris_peers_seeing // 0), ($r.total_ris_peers // 0)] | map(tostring) | join("\u001f")' <<< "${vues}${historique}")
wait $! || lecture_ratee
if (( voisins == 0 )); then
    signaler $CRITICAL "préfixe annoncé nulle part : aucun collecteur ne le voit"
    conclure ""
fi
# La part est mesurée toutes les huit heures ; l'origine, elle, est lue en direct
part=100
(( reference > 0 )) && part=$((visible * 100 / reference))
if (( part < ${visibilite_critical%.*} )); then signaler $CRITICAL "vu par ${part} % des collecteurs seulement (seuil ${visibilite_critical})"
elif (( part < ${visibilite_warning%.*} )); then signaler $WARNING "vu par ${part} % des collecteurs seulement (seuil ${visibilite_warning})"; fi
annonceurs=""; sans_roa=""
while IFS="$SEP" read -r as nombre; do
    [[ -z "$as" ]] && continue
    annonceurs+="${annonceurs:+, }AS${as}"
    [[ -n "$origine" && ",${origine//[ASas ]/}," != *",${as},"* ]] && signaler $CRITICAL "annoncé par AS${as}, inattendu, chez ${nombre} voisin(s)"
    if (( sans_rpki == 0 )); then
        appel_json "/data/rpki-validation/data.json?resource=${as}&prefix=${hote}&sourceapp=sonde" validation
        case $(jq -r '.data.status // ""' <<< "$validation") in
            valid) ;;
            unknown) sans_roa=", sans ROA pour AS${as}" ;;
            invalid*) signaler $CRITICAL "annonce de AS${as} invalide au sens RPKI : rejetée par les grands opérateurs" ;;
            *) signaler $UNKNOWN "état RPKI de AS${as} illisible" ;;
        esac
    fi
done < <(jq -r --arg p "$hote" '[.data.rrcs[].peers[] | select((.prefix | ascii_downcase) == ($p | ascii_downcase))] | group_by(.asn_origin)[] | [.[0].asn_origin, (length | tostring)] | join("\u001f")' <<< "$vues")
wait $! || lecture_ratee
perfdata+="'visibilite'=${part}%;${visibilite_warning}:;${visibilite_critical}:;0;100 "
mesure voisins "$voisins"
conclure "annoncé par ${annonceurs}, vu par ${part} % des collecteurs${sans_roa}"
