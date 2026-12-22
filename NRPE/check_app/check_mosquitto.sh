#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_mosquitto.sh
# Description : Supervise un serveur MQTT Mosquitto par ses rubriques $SYS :
#               clients, messages abandonnés, abonnements et trafic
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_mosquitto.sh <ip> [-p <n>] [-S] [-f <n>] [-w <n>]
#               [-n <n>] [-m <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Mosquitto abandonne les messages destinés à un client trop lent ou absent dès
# que sa file (max_queued_messages, 1000 par défaut) est pleine. Seul un
# compteur de $SYS le dit.
#
# La sonde parle MQTT elle-même, sans mosquitto_sub : connexion, abonnement à
# $SYS/broker/#, puis lecture des valeurs conservées par le serveur.
#
# Contrôles :
#   - injoignable, ou connexion MQTT refusée par le serveur → CRITICAL ; compte
#     refusé → UNKNOWN
#   - messages abandonnés sur la fenêtre ≥ -w (défaut 1) → WARNING
#   - moins de -n clients connectés → CRITICAL ; au moins -m clients
#     (facultatif) → WARNING
#   - rubriques $SYS illisibles ou désactivées (sys_interval 0) → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/mosquitto_credentials.conf ;
# facultatif) :
# Compte autorisé à lire $SYS/# :
#   MQTT_USER="..."
#   MQTT_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_mosquitto.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_mosquitto.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=1883
tls=0
fenetre=15
abandons=1
minimum=0
maximum=""
fichier_creds="/etc/centreon/mosquitto_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Mosquitto (premier argument)
  -p  Port (défaut 1883)
  -S  Connexion chiffrée (port 8883 en général)
  -f  Fenêtre d'observation des compteurs, en minutes (défaut 15)
  -w  Messages abandonnés sur la fenêtre avant WARNING (défaut 1)
  -n  Nombre minimal de clients connectés (défaut 0)
  -m  Nombre de clients connectés avant WARNING (facultatif)
  -C  Fichier d'identifiants (défaut /etc/centreon/mosquitto_credentials.conf)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Sf:w:n:m:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) tls=1 ;;
        f) fenetre="$OPTARG" ;;
        w) abandons="$OPTARG" ;;
        n) minimum="$OPTARG" ;;
        m) maximum="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port fenetre abandons minimum maximum delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in od timeout; do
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

prefixe="Mosquitto ${hote}"
etat=$OK
problemes=()
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_mosquitto_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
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

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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

# Longueur au format MQTT (7 bits par octet), puis chaîne précédée de sa taille sur 2 octets
longueur() {
    local n=$1 o
    while :; do
        o=$((n % 128)); n=$((n / 128))
        (( n > 0 )) && o=$((o + 128))
        printf '\\x%02x' "$o"
        (( n == 0 )) && break
    done
}
chaine() { local LC_ALL=C; printf '\\x%02x\\x%02x' $((${#1} / 256)) $((${#1} % 256)); printf '%s' "$1" | od -An -v -tx1 | tr -d '\n' | sed 's/ /\\x/g'; }
# Taille en octets d'un texte échappé (\xNN)
taille() { echo $((${#1} / 4)); }

drapeaux=2
charge=$(chaine "sonde-$$-${RANDOM}")
if [[ -n "${MQTT_USER:-}" ]]; then
    drapeaux=$((drapeaux + 128)); charge+=$(chaine "$MQTT_USER")
    [[ -n "${MQTT_PASS:-}" ]] && { drapeaux=$((drapeaux + 64)); charge+=$(chaine "$MQTT_PASS"); }
fi
entete="$(chaine MQTT)\\x04$(printf '\\x%02x' "$drapeaux")\\x00\\x1e"
connexion="\\x10$(longueur $(( $(taille "$entete") + $(taille "$charge") )))${entete}${charge}"
rubriques="\\x00\\x01$(chaine '$SYS/broker/#')\\x00"
abonnement="\\x82$(longueur "$(taille "$rubriques")")${rubriques}"

lecture=3
(( ${delai%.*} < 6 )) && lecture=2
dialogue() { printf '%b' "$connexion"; sleep 0.5; printf '%b' "$abonnement"; sleep "$lecture"; printf '\xe0\x00'; }
if (( tls == 1 )); then
    command -v openssl >/dev/null 2>&1 || { echo "UNKNOWN - openssl introuvable"; exit $UNKNOWN; }
    octets_recus=$(dialogue | timeout "$delai" openssl s_client -quiet -connect "${hote}:${port}" 2>/dev/null | od -An -v -tu1 -w1)
else
    if ! timeout "$delai" bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$hote" "$port" 2>/dev/null; then
        echo "CRITICAL - ${prefixe} : port ${port} injoignable"
        exit $CRITICAL
    fi
    exec 3<>"/dev/tcp/${hote}/${port}"
    dialogue >&3 &
    octets_recus=$(timeout "$delai" cat <&3 | od -An -v -tu1 -w1)
    exec 3>&-
fi
# Découpe les paquets : type 2 = réponse à la connexion, type 3 = message publié
rubriques_lues=$(LC_ALL=C awk -v sep="$SEP" '
    { o[n++] = $1 + 0 }
    END {
        for (i = 0; i < n; ) {
            type = int(o[i] / 16); i++
            l = 0; m = 1
            do { b = o[i++]; l += (b % 128) * m; m *= 128 } while (b >= 128 && i < n)
            if (type == 2) print "connexion" sep o[i + 1]
            if (type == 3) {
                t = o[i] * 256 + o[i + 1]; nom = ""; val = ""
                for (j = i + 2; j < i + 2 + t; j++) nom = nom sprintf("%c", o[j])
                for (j = i + 2 + t; j < i + l; j++) val = val sprintf("%c", o[j])
                print nom sep val
            }
            i += l
        }
    }' <<< "$octets_recus")
retour_connexion=$(awk -F"$SEP" '$1 == "connexion" { print $2; exit }' <<< "$rubriques_lues")
case $retour_connexion in
    0) ;;
    4|5) echo "UNKNOWN - ${prefixe} : compte refusé, identifiants à vérifier"; exit $UNKNOWN ;;
    "") echo "CRITICAL - ${prefixe} : aucune réponse MQTT sur le port ${port}"; exit $CRITICAL ;;
    *) echo "CRITICAL - ${prefixe} : connexion refusée par le serveur (code ${retour_connexion})"; exit $CRITICAL ;;
esac
# Dernière valeur reçue d'une rubrique de $SYS/broker/
rubrique() { awk -F"$SEP" -v r="\$SYS/broker/$1" '$1 == r { v = $2 } END { print v }' <<< "$rubriques_lues"; }
version=$(rubrique version)
clients=$(rubrique clients/connected)
[[ -z "$clients" ]] && { echo "UNKNOWN - ${prefixe} : connexion acceptée mais rubriques \$SYS illisibles (droits du compte ou sys_interval 0)"; exit $UNKNOWN; }
abandonnes=$(rubrique publish/messages/dropped)
recus=$(rubrique messages/received)
abonnements=$(rubrique subscriptions/count)
hausse_de abandonnes "${abandonnes:-0}"; perdus=$hausse
hausse_de recus "${recus:-0}"
enregistrer
comparer "$perdus" "$abandons" "" "${perdus} message(s) abandonné(s) en ${fenetre} min"
(( clients < ${minimum%.*} )) && signaler $CRITICAL "${clients} client(s) connecté(s), ${minimum} attendu(s) au moins"
comparer "$clients" "$maximum" "" "${clients} clients connectés"
mesure clients "$clients" "" "$maximum"
mesure messages_recus "$hausse"
mesure messages_abandonnes "$perdus" "" "$abandons"
mesure abonnements "${abonnements:-0}"
conclure "${version:-version masquée}, ${clients} client(s), ${abonnements:-0} abonnement(s), ${hausse} message(s) reçu(s) en ${fenetre} min"
