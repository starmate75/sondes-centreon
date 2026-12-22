#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_dnsmasq.sh
# Description : Interroge un serveur dnsmasq sur ses propres compteurs, par une
#               requête DNS : cache trop petit et résolveurs amont en échec
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_dnsmasq.sh <ip> [-p <n>] [-w <n>] [-c <n>] [-e <n>]
#               [-m <n>] [-n <valeur>] [-f <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# dnsmasq se trouve dans la plupart des box, routeurs et petits serveurs, avec
# un cache de 150 noms par défaut : une page web moderne en demande cinquante.
# Il publie ses compteurs par le DNS lui-même (classe CHAOS), sans rien
# installer.
#
# Contrôles :
#   - serveur muet, ou incapable de résoudre un nom inédit du domaine -n →
#     CRITICAL
#   - compteurs refusés (option no-ident, ou autre logiciel) → UNKNOWN
#   - résolveur amont répondant par une erreur à ≥ -w / -c % des requêtes de la
#     période (défaut 10 / 50) ; un résolveur muet n'est pas compté par dnsmasq
#   - noms chassés du cache avant leur terme ≥ -e (défaut 1000) → WARNING :
#     cache-size à augmenter
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_dnsmasq.sh 192.0.2.10
#
#   Petit réseau, sur une journée :
#   ./check_dnsmasq.sh 192.0.2.10 -f 1440 -m 5
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_dnsmasq.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=53
seuil_warning=10
seuil_critical=50
evictions=1000
minimum=20
nom="example.com"
fenetre=60
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur dnsmasq (premier argument)
  -p  Port (défaut 53)
  -w  Requêtes en échec chez un résolveur amont avant WARNING, en % (défaut 10)
  -c  Requêtes en échec chez un résolveur amont avant CRITICAL, en % (défaut
      50)
  -e  Noms chassés du cache avant leur terme, sur la période, avant WARNING
      (défaut 1000)
  -m  Requêtes envoyées à un résolveur en dessous desquelles il n'est pas jugé
      (défaut 20)
  -n  Domaine à résoudre, vide pour ne pas tester (défaut example.com)
  -f  Période examinée, en minutes (défaut 60)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:w:c:e:m:n:f:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        e) evictions="$OPTARG" ;;
        m) minimum="$OPTARG" ;;
        n) nom="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port seuil_warning seuil_critical evictions minimum fenetre delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v dig >/dev/null 2>&1 || { echo "UNKNOWN - dig introuvable"; exit $UNKNOWN; }

prefixe="dnsmasq ${hote}"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_dnsmasq_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
premier_releve=""
[[ -s "$fichier_etat" ]] || premier_releve="premier relevé, hausses connues au prochain passage"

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

# Lit un compteur publié en classe CHAOS ; vide si le serveur ne le donne pas
lire_chaos() { dig +short +time="${delai%.*}" +tries=1 -p "$port" "@${hote}" CH TXT "$1.bind" 2>/dev/null | grep -v '^;' | sed 's/^"//;s/"$//;s/" "/\n/g'; }
essai=$(dig +time="${delai%.*}" +tries=2 -p "$port" "@${hote}" CH TXT cachesize.bind 2>&1)
grep -q 'status:' <<< "$essai" || { echo "CRITICAL - ${prefixe} : aucune réponse DNS sur le port ${port}"; exit $CRITICAL; }
taille=$(sed -nE 's/^cachesize\.bind\..*"([0-9]+)"$/\1/p' <<< "$essai")
[[ -n "$taille" ]] || { echo "UNKNOWN - ${prefixe} : compteurs non publiés, autre logiciel que dnsmasq ou option no-ident"; exit $UNKNOWN; }
trouvees=$(lire_chaos hits); manquees=$(lire_chaos misses); chassees=$(lire_chaos evictions); amont=$(lire_chaos servers)
hausse_de trouvees "${trouvees:-0}"; trouvees=$hausse
hausse_de manquees "${manquees:-0}"; manquees=$hausse
hausse_de chassees "${chassees:-0}"; chassees=$hausse
if [[ -n "$nom" ]]; then
    # Un nom inventé n'est jamais en cache : la question part forcément vers l'extérieur
    verdict=$(dig +time="${delai%.*}" +tries=1 -p "$port" "@${hote}" "supervision-${RANDOM}${RANDOM}.${nom}" 2>&1 | sed -nE 's/.*status: ([A-Z]+),.*/\1/p')
    [[ "$verdict" == "NOERROR" || "$verdict" == "NXDOMAIN" ]] || signaler $CRITICAL "résolution de ${nom} en échec (${verdict:-aucune réponse})"
fi
nb=0
while read -r resolveur envoyees ratees _; do
    [[ "$ratees" =~ ^[0-9]+$ ]] || continue
    nb=$((nb + 1)); hausse_de "envoi_${resolveur}" "$envoyees"; envoyees=$hausse; hausse_de "echec_${resolveur}" "$ratees"; ratees=$hausse
    (( envoyees >= ${minimum%.*} )) || continue
    part=$((ratees * 100 / envoyees))
    comparer "$part" "$seuil_warning" "$seuil_critical" "résolveur ${resolveur%#53} : ${part} % d'échecs sur ${envoyees} requêtes"
done <<< "$amont"
enregistrer
comparer "$chassees" "$evictions" "" "${chassees} noms chassés du cache avant leur terme, cache de ${taille} trop petit"
total=$((trouvees + manquees)); part_cache=$(( total > 0 ? trouvees * 100 / total : 0 ))
mesure requetes "$total"
mesure cache_utile "$part_cache" "%"
mesure noms_chasses "$chassees" "" "$evictions"
mesure resolveurs_amont "$nb"
conclure "${total} requête(s) en ${fenetre} min, ${part_cache} % servies par le cache (${taille} noms), ${nb} résolveur(s) amont"
