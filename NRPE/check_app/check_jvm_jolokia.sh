#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_jvm_jolokia.sh
# Description : Supervise une JVM (Tomcat, ActiveMQ, Kafka, Elasticsearch,
#               application Spring…) par son agent Jolokia (JMX en HTTP/JSON) :
#               mémoire de la vieille génération après ramasse-miettes,
#               part du temps passé en GC, interblocages de threads, threads
#               et descripteurs de fichiers
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_jvm_jolokia.sh <ip> [-p <port>] [-u <chemin>] [-S] [-k]
#               [-C <credentials>] [-w <%>] [-c <%>] [-g <%>] [-G <%>]
#               [-f <%>] [-F <%>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le taux d'occupation du tas à un instant donné ne veut rien dire : une JVM
# saine monte à 95 % entre deux collectes puis redescend. Le signe d'une fuite
# ou d'un tas sous-dimensionné, c'est ce qui RESTE après une collecte de la
# vieille génération (CollectionUsage du pool Old Gen / Tenured), et le temps
# que la JVM consacre à collecter au lieu de travailler. Une JVM qui passe
# 30 % de son temps en GC répond encore au port HTTP, mais ses temps de
# réponse explosent bien avant l'OutOfMemoryError.
#
# Contrôles :
#   - vieille génération après GC au-delà de -w / -c %       (défaut 80 / 90)
#   - temps passé en GC depuis le contrôle précédent -g / -G % (défaut 10 / 25)
#   - threads en interblocage (findDeadlockedThreads)        → CRITICAL
#   - descripteurs de fichiers ouverts -f / -F %             (défaut 80 / 90)
# Le temps de GC est calculé par différence avec le contrôle précédent
# (fichier d'état dans /var/tmp) : le premier contrôle et celui qui suit un
# redémarrage de la JVM ne le mesurent pas.
#
# Fichier d'identifiants (-C, défaut /etc/centreon/jolokia_credentials.conf ;
# absent = sans authentification) :
#   JOLOKIA_USER="supervision"
#   JOLOKIA_PASS="..."
# ActiveMQ expose Jolokia sur sa console : -p 8161 -u /api/jolokia, avec un
# en-tête Origin exigé par sa politique jolokia-access.xml (envoyé d'office).
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Agent Jolokia autonome (javaagent) sur le port 8778 :
#   ./check_jvm_jolokia.sh 10.243.210.125
#
#   Console ActiveMQ :
#   ./check_jvm_jolokia.sh 10.243.210.126 -p 8161 -u /api/jolokia -C /etc/centreon/activemq_jolokia.conf
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_jvm_jolokia.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

ip=""
port=8778
chemin="/jolokia"
schema="http"
insecure=0
fichier_creds="/etc/centreon/jolokia_credentials.conf"
creds_explicite=0
old_warning=80
old_critical=90
gc_warning=10
gc_critical=25
fd_warning=80
fd_critical=90
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse de la JVM (premier argument)
  -p  Port de l'agent Jolokia (défaut 8778)
  -u  Chemin de l'agent (défaut /jolokia ; ActiveMQ : /api/jolokia)
  -S  HTTPS
  -k  Ne pas vérifier le certificat HTTPS
  -C  Fichier d'identifiants JOLOKIA_USER / JOLOKIA_PASS
      (défaut /etc/centreon/jolokia_credentials.conf ; absent = sans authentification)
  -w / -c  Vieille génération après GC, en % (défaut 80 / 90)
  -g / -G  Temps passé en GC depuis le contrôle précédent, en % (défaut 10 / 25)
  -f / -F  Descripteurs de fichiers ouverts, en % du maximum (défaut 80 / 90)
  -t  Délai HTTP en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    ip=$1
    shift
fi

while getopts "p:u:SkC:w:c:g:G:f:F:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        u) chemin="$OPTARG" ;;
        S) schema="https" ;;
        k) insecure=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) old_warning="$OPTARG" ;;
        c) old_critical="$OPTARG" ;;
        g) gc_warning="$OPTARG" ;;
        G) gc_critical="$OPTARG" ;;
        f) fd_warning="$OPTARG" ;;
        F) fd_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$ip" ]] && { echo "UNKNOWN - Adresse de la JVM manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

options_curl=(-sS --max-time "$delai" -H 'Content-Type: application/json' -H "Origin: ${schema}://${ip}:${port}")
(( insecure == 1 )) && options_curl+=(-k)
if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
    if [[ -n "${JOLOKIA_USER:-}" ]]; then
        # Identifiants passés par fichier : ni la ligne de commande ni ps ne les voient
        config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
        trap 'rm -f "$config_curl"' EXIT
        chmod 600 "$config_curl"
        printf 'user = "%s:%s"\n' "$JOLOKIA_USER" "${JOLOKIA_PASS:-}" > "$config_curl"
        options_curl+=(--config "$config_curl")
    fi
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi

url="${schema}://${ip}:${port}${chemin%/}/"

# Requête groupée : une seule connexion pour tous les MBeans
requete='[
  {"type":"read","mbean":"java.lang:type=MemoryPool,name=*","attribute":["CollectionUsage","Type"]},
  {"type":"read","mbean":"java.lang:type=GarbageCollector,name=*","attribute":"CollectionTime"},
  {"type":"read","mbean":"java.lang:type=Runtime","attribute":["Uptime","StartTime"]},
  {"type":"read","mbean":"java.lang:type=Threading","attribute":"ThreadCount"},
  {"type":"exec","mbean":"java.lang:type=Threading","operation":"findDeadlockedThreads"},
  {"type":"read","mbean":"java.lang:type=OperatingSystem","attribute":["OpenFileDescriptorCount","MaxFileDescriptorCount"]},
  {"type":"read","mbean":"java.lang:type=Memory","attribute":"HeapMemoryUsage"}
]'

reponse=$(curl "${options_curl[@]}" -w '\n%{http_code}' -X POST --data "$requete" "$url" 2>&1)
code_http=$(tail -1 <<< "$reponse")
reponse=$(sed '$d' <<< "$reponse")
case $code_http in
    200) ;;
    401|403) echo "CRITICAL - JVM ${ip}:${port} : accès Jolokia refusé (HTTP ${code_http}, identifiants ou politique d'origine)"; exit $CRITICAL ;;
    404) echo "CRITICAL - JVM ${ip}:${port} : agent Jolokia absent à ${chemin} (HTTP 404)"; exit $CRITICAL ;;
    000) echo "CRITICAL - JVM ${ip}:${port} : injoignable ($(head -1 <<< "$reponse" | sed 's/^curl: ([0-9]*) //' | cut -c1-100))"; exit $CRITICAL ;;
    *) echo "CRITICAL - JVM ${ip}:${port} : réponse HTTP ${code_http}"; exit $CRITICAL ;;
esac
jq -e 'type == "array"' <<< "$reponse" >/dev/null 2>&1 || { echo "UNKNOWN - JVM ${ip}:${port} : réponse Jolokia inattendue (pas un tableau JSON)"; exit $UNKNOWN; }

# Une erreur sur un MBean est rapportée dans l'élément, pas dans le code HTTP
erreur=$(jq -r '[.[] | select(.status != 200) | .error] | first // empty' <<< "$reponse")

# Pool de vieille génération : le pool HEAP qui a un CollectionUsage et dont le
# nom désigne la génération ancienne (G1 Old Gen, PS Old Gen, Tenured Gen, CMS
# Old Gen, ZGC Old Generation) ; à défaut, le pool HEAP le plus grand
pool=$(jq -r '
    .[0].value // {} | to_entries
    | map(select(.value.Type == "HEAP" and .value.CollectionUsage != null))
    | (map(select(.key | test("Old|Tenured"; "i"))) + sort_by(-.value.CollectionUsage.max)) | first // empty
    | [(.key | capture("name=(?<n>[^,]+)").n), .value.CollectionUsage.used, .value.CollectionUsage.max] | @tsv' <<< "$reponse")
heap_max=$(jq -r '.[6].value.max // -1' <<< "$reponse")
IFS=$'\t' read -r nom_pool old_used old_max <<< "$pool"
[[ -z "$nom_pool" ]] && { echo "UNKNOWN - JVM ${ip}:${port} : aucun pool mémoire de vieille génération lisible${erreur:+ (${erreur:0:100})}"; exit $UNKNOWN; }
(( old_max <= 0 )) && old_max=$heap_max
old_pct=$(( old_max > 0 ? old_used * 100 / old_max : 0 ))

gc_total=$(jq -r '[.[1].value // {} | .[] | .CollectionTime // 0] | add // 0' <<< "$reponse")
uptime_ms=$(jq -r '.[2].value.Uptime // 0' <<< "$reponse")
demarrage=$(jq -r '.[2].value.StartTime // 0' <<< "$reponse")
threads=$(jq -r '.[3].value // 0' <<< "$reponse")
# Les politiques Jolokia restrictives (ActiveMQ) interdisent les opérations
# exec : l'interblocage n'est alors pas mesuré, ce qui doit se lire en sortie
interblocages=$(jq -r 'if .[4].status == 200 then (.[4].value // [] | length) else empty end' <<< "$reponse")
fd_ouverts=$(jq -r '.[5].value.OpenFileDescriptorCount // empty' <<< "$reponse")
fd_max=$(jq -r '.[5].value.MaxFileDescriptorCount // empty' <<< "$reponse")

# ── Temps de GC depuis le contrôle précédent ───────────────────────────────
etat_fichier="/var/tmp/check_jvm_jolokia_$(id -u)_${ip//[^A-Za-z0-9.]/_}_${port}.etat"
gc_pct=""
if [[ -r "$etat_fichier" ]]; then
    read -r prec_demarrage prec_uptime prec_gc < "$etat_fichier"
    if [[ "$prec_demarrage" == "$demarrage" ]] && (( uptime_ms > prec_uptime )); then
        gc_pct=$(( (gc_total - prec_gc) * 100 / (uptime_ms - prec_uptime) ))
    fi
fi
echo "$demarrage $uptime_ms $gc_total" > "$etat_fichier" 2>/dev/null

etat=$OK
problemes=()
# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

if [[ -n "$interblocages" ]] && (( interblocages > 0 )); then
    signaler $CRITICAL "${interblocages} thread(s) en interblocage"
fi
if (( old_pct >= old_critical )); then
    signaler $CRITICAL "${nom_pool} à ${old_pct} % après GC"
elif (( old_pct >= old_warning )); then
    signaler $WARNING "${nom_pool} à ${old_pct} % après GC"
fi
if [[ -n "$gc_pct" ]]; then
    if (( gc_pct >= gc_critical )); then
        signaler $CRITICAL "${gc_pct} % du temps en GC"
    elif (( gc_pct >= gc_warning )); then
        signaler $WARNING "${gc_pct} % du temps en GC"
    fi
fi
fd_pct=""
if [[ -n "$fd_ouverts" && -n "$fd_max" ]] && (( fd_max > 0 )); then
    fd_pct=$(( fd_ouverts * 100 / fd_max ))
    if (( fd_pct >= fd_critical )); then
        signaler $CRITICAL "${fd_ouverts}/${fd_max} descripteurs ouverts"
    elif (( fd_pct >= fd_warning )); then
        signaler $WARNING "${fd_ouverts}/${fd_max} descripteurs ouverts"
    fi
fi

perfdata="'old_gen_apres_gc'=${old_pct}%;${old_warning};${old_critical};0;100 'old_gen_octets'=${old_used}B;;;0;${old_max}"
[[ -n "$gc_pct" ]] && perfdata+=" 'temps_gc'=${gc_pct}%;${gc_warning};${gc_critical};0;100"
perfdata+=" 'threads'=${threads};;;0"
[[ -n "$interblocages" ]] && perfdata+=" 'interblocages'=${interblocages};;1;0"
[[ -n "$fd_pct" ]] && perfdata+=" 'descripteurs'=${fd_ouverts};;;0;${fd_max}"
perfdata+=" 'uptime'=$((uptime_ms / 1000))s;;;0"

if (( etat != OK )); then
    etiquette="WARNING"
    (( etat == CRITICAL )) && etiquette="CRITICAL"
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "${etiquette} - JVM ${ip}:${port} : ${detail% / } | ${perfdata}"
    exit $etat
fi

texte_interblocage="aucun interblocage"
[[ -z "$interblocages" ]] && texte_interblocage="interblocages non contrôlés (opération exec refusée par la politique Jolokia)"
texte_gc="GC non mesuré (premier contrôle ou redémarrage)"
[[ -n "$gc_pct" ]] && texte_gc="${gc_pct} % du temps en GC"
echo "OK - JVM ${ip}:${port} : ${nom_pool} à ${old_pct} % après GC, ${texte_gc}, ${threads} threads, ${texte_interblocage} | ${perfdata}"
exit $OK
