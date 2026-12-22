#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_uwsgi.sh
# Description : Supervise un serveur d'applications uWSGI par son port de
#               statistiques : exécuteurs occupés, file d'attente et requêtes
#               tuées
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_uwsgi.sh <ip> [-p <n>] [-w <n>] [-c <n>] [-q <n>]
#               [-f <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand tous les exécuteurs sont pris, les requêtes patientent dans la file du
# noyau (100 places par défaut), puis Nginx répond 502. Un exécuteur tué pour
# lenteur (harakiri) laisse une ligne de journal et un visiteur sans réponse.
# Activer les statistiques : stats = 127.0.0.1:1717
#
# Contrôles :
#   - injoignable → CRITICAL ; réponse sans statistiques uWSGI → UNKNOWN
#   - exécuteurs occupés ≥ -w / -c % (défaut 80 / 100)
#   - connexions en file ≥ -q (défaut 1) → WARNING ; file débordée sur la
#     fenêtre → CRITICAL
#   - requêtes tuées (harakiri) sur la fenêtre → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_uwsgi.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_uwsgi.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=1717
occupation_warning=80
occupation_critical=100
file_warning=1
fenetre=15
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur uWSGI (premier argument)
  -p  Port (défaut 1717)
  -w  Exécuteurs occupés avant WARNING, en % (défaut 80)
  -c  Exécuteurs occupés avant CRITICAL, en % (défaut 100)
  -q  Connexions dans la file d'attente avant WARNING (défaut 1)
  -f  Fenêtre d'observation des compteurs, en minutes (défaut 15)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:w:c:q:f:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        w) occupation_warning="$OPTARG" ;;
        c) occupation_critical="$OPTARG" ;;
        q) file_warning="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port occupation_warning occupation_critical file_warning fenetre delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="uWSGI ${hote}"
etat=$OK
problemes=()
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_uwsgi_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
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

reponse=$(timeout "$delai" bash -c 'exec 3<>"/dev/tcp/$0/$1" || exit 9; cat <&3' "$hote" "$port" 2>/dev/null)
(( $? == 9 )) && { echo "CRITICAL - ${prefixe} : port ${port} injoignable"; exit $CRITICAL; }
# Statistiques servies en HTTP (stats-http) : retirer les en-têtes
[[ "$reponse" == HTTP/* ]] && reponse=$(sed '1,/^\r*$/d' <<< "$reponse")
jq -e '.workers' <<< "$reponse" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : le port ${port} ne rend pas les statistiques d'uWSGI"; exit $UNKNOWN; }
IFS="$SEP" read -r version file debordements total occupes tuees requetes exceptions < <(jq -r '[.version // "?", ([.listen_queue // 0, (.sockets[]?.queue // 0)] | max), .listen_queue_errors // 0,
    ([.workers[] | select(.status != "cheap")] | length), ([.workers[] | select(.status | startswith("busy"))] | length),
    ([.workers[].harakiri_count // 0] | add // 0), ([.workers[].requests // 0] | add // 0), ([.workers[].exceptions // 0] | add // 0)] | map(tostring) | join("\u001f")' <<< "$reponse")
hausse_de debordements "$debordements"; debordees=$hausse
hausse_de tuees "$tuees"; tuees_recentes=$hausse
hausse_de exceptions "$exceptions"; exceptions_recentes=$hausse
hausse_de requetes "$requetes"
enregistrer
(( total == 0 )) && { echo "CRITICAL - ${prefixe} : aucun exécuteur en marche"; exit $CRITICAL; }
taux=$((occupes * 100 / total))
comparer "$taux" "$occupation_warning" "$occupation_critical" "${occupes} exécuteurs occupés sur ${total}"
comparer "$file" "$file_warning" "" "${file} connexion(s) en file d'attente"
(( debordees > 0 )) && signaler $CRITICAL "file d'attente débordée ${debordees} fois en ${fenetre} min"
(( tuees_recentes > 0 )) && signaler $WARNING "${tuees_recentes} requête(s) tuée(s) pour lenteur en ${fenetre} min"
mesure executeurs_occupes "$taux" % "$occupation_warning" "$occupation_critical"
mesure file_attente "$file" "" "$file_warning"
mesure requetes "$hausse"
mesure requetes_tuees "$tuees_recentes" "" 1
mesure exceptions "$exceptions_recentes"
conclure "version ${version}, ${occupes} exécuteur(s) occupé(s) sur ${total}, ${hausse} requête(s) en ${fenetre} min"
