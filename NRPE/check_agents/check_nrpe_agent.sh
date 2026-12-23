#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nrpe_agent.sh
# Description : Contrôle l'agent NRPE d'un hôte : version, temps de réponse,
#               chiffrement, certificat et passage d'arguments
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_nrpe_agent.sh <ip> [-p <n>] [-w <n>] [-c <n>]
#               [-m <valeur>] [-j <n>] [-s] [-a] [-B <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un agent lent fait passer tous les services de l'hôte en UNKNOWN pour
# dépassement, un agent en version 2 ou 3 impose un chiffrement que les
# systèmes récents refusent. Cette sonde le dit une fois, au lieu de trente.
#
# Contrôles :
#   - Agent injoignable ou qui refuse le poller → CRITICAL
#   - Agent sans chiffrement → WARNING
#   - Version plus ancienne que -m → WARNING
#   - Temps de réponse, connexion chiffrée comprise
#   - Certificat expiré → CRITICAL, bientôt expiré → WARNING ; agent sans
#     certificat (chiffrement anonyme, réglage d'origine) → dit, WARNING avec
#     -s
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_nrpe_agent.sh 192.0.2.10
#
#   Certificat exigé et arguments interdits :
#   ./check_nrpe_agent.sh 192.0.2.10 -s -a
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_nrpe_agent.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
port=5666
reponse_warn=1000
reponse_crit=5000
version_min="4.0"
jours_certificat=30
exiger_certificat=0
refuser_arguments=0
binaire=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Agent NRPE (premier argument)
  -p  Port (défaut 5666)
  -w  Temps de réponse en ms, WARNING (défaut 1000)
  -c  Temps de réponse en ms, CRITICAL (défaut 5000)
  -m  Version minimale, WARNING en dessous (défaut 4.0)
  -j  Jours restants du certificat, WARNING (défaut 30)
  -s  Exiger un certificat : chiffrement anonyme → WARNING
  -a  Signaler un agent qui accepte des arguments (dont_blame_nrpe=1)
  -B  Chemin de check_nrpe (défaut : recherché)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:w:c:m:j:saB:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        w) reponse_warn="$OPTARG" ;;
        c) reponse_crit="$OPTARG" ;;
        m) version_min="$OPTARG" ;;
        j) jours_certificat="$OPTARG" ;;
        s) exiger_certificat=1 ;;
        a) refuser_arguments=1 ;;
        B) binaire="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port reponse_warn reponse_crit jours_certificat delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v timeout >/dev/null 2>&1 || { echo "UNKNOWN - timeout introuvable"; exit $UNKNOWN; }

prefixe="Agent NRPE ${hote}"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Comme comparer, pour une valeur dont la baisse est à signaler
comparer_bas() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 <= c + 0) ? 2 : (w != "" && v + 0 <= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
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
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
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

if [[ -z "$binaire" ]]; then
    for binaire in /usr/lib/nagios/plugins/check_nrpe /usr/lib64/nagios/plugins/check_nrpe /usr/lib/centreon/plugins/check_centreon_nrpe3 /usr/local/nagios/libexec/check_nrpe; do
        [[ -x "$binaire" ]] && break
    done
fi
[[ -x "$binaire" ]] || { echo "UNKNOWN - check_nrpe introuvable (chemin par -B)"; exit $UNKNOWN; }
adresse=$hote
[[ "$hote" == *:* ]] && adresse="[${hote}]"

debut=$(date +%s%N)
reponse=$(timeout "$((${delai%.*} + 2))" "$binaire" -H "$hote" -p "$port" -t "${delai%.*}" 2>&1)
retour=$?
duree_ms=$(( ($(date +%s%N) - debut) / 1000000 ))
chiffre=1
if (( retour != 0 )); then
    # Un agent bâti ou lancé sans TLS ne répond qu'en clair
    if clair=$(timeout "$((${delai%.*} + 2))" "$binaire" -n -H "$hote" -p "$port" -t "${delai%.*}" 2>&1); then
        reponse=$clair; chiffre=0
        signaler $WARNING "échanges en clair, agent sans chiffrement"
    else
        motif=$(grep -v '^ *$' <<< "$reponse" | tail -1 | tr '|' '/' | cut -c1-140)
        echo "CRITICAL - ${prefixe} : pas de réponse sur le port ${port} (${motif:-délai dépassé} ; agent arrêté, ou poller absent de allowed_hosts)"
        exit $CRITICAL
    fi
fi
[[ "$reponse" =~ v([0-9]+\.[0-9]+[0-9.]*) ]] || { echo "UNKNOWN - ${prefixe} : réponse inattendue (${reponse:0:100})"; exit $UNKNOWN; }
version=${BASH_REMATCH[1]}
if [[ -n "$version_min" && "$version" != "$version_min" && "$(printf '%s\n%s\n' "$version" "$version_min" | sort -V | head -1)" == "$version" ]]; then
    signaler $WARNING "version ${version}, antérieure à ${version_min}"
fi
comparer "$duree_ms" "$reponse_warn" "$reponse_crit" "réponse en ${duree_ms} ms"
mesure reponse "$duree_ms" ms "$reponse_warn" "$reponse_crit"

chiffrement=""
if (( chiffre == 1 )) && command -v openssl >/dev/null 2>&1; then
    fin=$(timeout "$delai" openssl s_client -connect "${adresse}:${port}" 2>/dev/null </dev/null | openssl x509 -noout -enddate 2>/dev/null)
    if [[ -n "$fin" ]]; then
        reste=$(( ($(date -d "${fin#*=}" +%s) - $(date +%s)) / 86400 ))
        if (( reste < 0 )); then signaler $CRITICAL "certificat expiré depuis $((-reste)) j"
        else comparer_bas "$reste" "$jours_certificat" "" "certificat expirant dans ${reste} j"; fi
        mesure certificat "$reste"
        chiffrement=", certificat valable ${reste} j"
    else
        chiffrement=", chiffrement sans certificat"
        (( exiger_certificat == 1 )) && signaler $WARNING "chiffrement anonyme : l'identité de l'agent n'est pas vérifiable"
    fi
fi
if (( refuser_arguments == 1 )); then
    options=()
    (( chiffre == 0 )) && options=(-n)
    # Un agent qui refuse les arguments ferme la connexion sans dire « not defined »
    essai=$(timeout "$((${delai%.*} + 2))" "$binaire" "${options[@]}" -H "$hote" -p "$port" -t "${delai%.*}" -c commande_inexistante -a essai 2>&1)
    [[ "$essai" == *"not defined"* ]] && signaler $WARNING "accepte des arguments (dont_blame_nrpe=1)"
fi
conclure "NRPE ${version}, réponse en ${duree_ms} ms${chiffrement}"
