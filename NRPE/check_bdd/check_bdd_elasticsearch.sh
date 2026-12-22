#!/usr/bin/env bash
# =============================================================================
# NOM         : check_bdd_elasticsearch.sh
# DESCRIPTION : Vérifie l'état d'un cluster Elasticsearch via l'API REST
# USAGE       : check_bdd_elasticsearch.sh -H <host> [-p <port>] [-u <user>] [-P <pass>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# EXIT CODES  : 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN
# =============================================================================
# CONFIGURATION DES CREDENTIALS :
#
#   Fichier : /etc/centreon/elasticsearch_credentials.conf
#   Format  :
#     ES_USER="elastic"
#     ES_PASSWORD="motdepasse"
#
#   Créer le fichier :
#     sudo bash -c 'cat > /etc/centreon/elasticsearch_credentials.conf << EOF
#     ES_USER="elastic"
#     ES_PASSWORD="motdepasse_ici"
#     EOF'
#     sudo chmod 640 /etc/centreon/elasticsearch_credentials.conf
#     sudo chown root:centreon-engine /etc/centreon/elasticsearch_credentials.conf
#
#   Les credentials peuvent aussi être passés en options : -u et -P
# =============================================================================
# EXEMPLES    :
#   check_bdd_elasticsearch.sh -H 10.172.120.216
#   check_bdd_elasticsearch.sh -H 10.172.120.216 -p 9200 -u elastic -P monpass
#   check_bdd_elasticsearch.sh -H 10.172.120.216 -t 20
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification sans authentification :
#   ./check_bdd_elasticsearch.sh -H 10.172.120.216
#
#   Avec port et authentification :
#   ./check_bdd_elasticsearch.sh -H 10.172.120.216 -p 9200 -u elastic -P monpass
#
#   Avec timeout personnalisé :
#   ./check_bdd_elasticsearch.sh -H 10.172.120.216 -t 20
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_bdd_elasticsearch.sh -H $HOSTADDRESS$ -p $_SERVICEPORT$$ -t $_SERVICETIMEOUT$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_bdd_elasticsearch]=/usr/lib/nagios/plugins/check_bdd_elasticsearch.sh -H $ARG1$ -p $ARG2$ -t $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_bdd_elasticsearch -a $HOSTADDRESS$ $_SERVICEPORT$$ $_SERVICETIMEOUT$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_bdd_elasticsearch : /usr/lib/nagios/plugins/check_bdd_elasticsearch.sh -H $ARG1$ -p $ARG2$ -t $ARG3$
#   Commande Centreon :
#   check_bdd_elasticsearch!$HOSTADDRESS$!$_SERVICEPORT$$!$_SERVICETIMEOUT$$
#
# =============================================================================
# =============================================================================

# --- Constantes Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Fichier de credentials ---
readonly CREDENTIALS_FILE="/etc/centreon/elasticsearch_credentials.conf"

# --- Valeurs par défaut ---
TIMEOUT=15
hote=""
port=9200
es_user=""
es_password=""

# --- Gestion des options ---
usage() {
    echo "Usage: $(basename "$0") -H <host> [-p <port>] [-u <user>] [-P <password>] [-t <timeout>]"
    echo "  -H  Hôte Elasticsearch (obligatoire)"
    echo "  -p  Port (défaut: 9200)"
    echo "  -u  Utilisateur (optionnel, ou via ${CREDENTIALS_FILE})"
    echo "  -P  Mot de passe (optionnel, ou via ${CREDENTIALS_FILE})"
    echo "  -t  Timeout en secondes (défaut: 15)"
    echo "  -h  Affiche cette aide"
    exit "${UNKNOWN}"
}

while getopts "H:p:u:P:t:h" opt; do
    case "${opt}" in
        H) hote="${OPTARG}" ;;
        p) port="${OPTARG}" ;;
        u) es_user="${OPTARG}" ;;
        P) es_password="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

# --- Validation ---
if [[ -z "${hote}" ]]; then
    echo "UNKNOWN - Hôte manquant (-H)"
    exit "${UNKNOWN}"
fi

if ! command -v curl &>/dev/null; then
    echo "UNKNOWN - Commande 'curl' introuvable"
    exit "${UNKNOWN}"
fi

if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - Commande 'jq' introuvable — installer jq"
    exit "${UNKNOWN}"
fi

# --- Chargement des credentials depuis le fichier si non fournis en option ---
if [[ -z "${es_user}" ]] || [[ -z "${es_password}" ]]; then
    if [[ -f "${CREDENTIALS_FILE}" ]]; then
        # Chargement sécurisé : on extrait uniquement ES_USER et ES_PASSWORD
        es_user_fichier=$(grep '^ES_USER=' "${CREDENTIALS_FILE}" | cut -d'"' -f2 | head -1)
        es_password_fichier=$(grep '^ES_PASSWORD=' "${CREDENTIALS_FILE}" | cut -d'"' -f2 | head -1)

        [[ -z "${es_user}" ]] && es_user="${es_user_fichier}"
        [[ -z "${es_password}" ]] && es_password="${es_password_fichier}"
    fi
fi

# --- Construction de l'URL de base ---
url_base="http://${hote}:${port}"

# --- Construction des options d'authentification curl ---
options_auth=()
if [[ -n "${es_user}" ]] && [[ -n "${es_password}" ]]; then
    options_auth=(-u "${es_user}:${es_password}")
fi

# --- Requête 1 : Santé du cluster (_cluster/health) ---
reponse_health=$(timeout "${TIMEOUT}" curl -s "${options_auth[@]}" \
    -H "Content-Type: application/json" \
    --connect-timeout "${TIMEOUT}" \
    "${url_base}/_cluster/health" 2>/dev/null)
code_curl=$?

if [[ "${code_curl}" -eq 124 ]]; then
    echo "CRITICAL - Timeout dépassé (${TIMEOUT}s) — Elasticsearch ${hote}:${port} ne répond pas | 'shards_unassigned'=0 'nodes'=0 'heap_pct'=0%"
    exit "${CRITICAL}"
fi

if [[ -z "${reponse_health}" ]]; then
    echo "CRITICAL - Aucune réponse d'Elasticsearch sur ${hote}:${port} | 'shards_unassigned'=0 'nodes'=0 'heap_pct'=0%"
    exit "${CRITICAL}"
fi

# --- Extraction des données de santé ---
statut_cluster=$(echo "${reponse_health}" | jq -r '.status // "unknown"' 2>/dev/null)
nb_noeuds=$(echo "${reponse_health}" | jq -r '.number_of_nodes // 0' 2>/dev/null)
shards_non_assignes=$(echo "${reponse_health}" | jq -r '.unassigned_shards // 0' 2>/dev/null)
shards_en_cours=$(echo "${reponse_health}" | jq -r '.initializing_shards // 0' 2>/dev/null)

if [[ -z "${statut_cluster}" ]] || [[ "${statut_cluster}" == "null" ]]; then
    echo "UNKNOWN - Impossible de décoder la réponse d'Elasticsearch : ${reponse_health:0:100}"
    exit "${UNKNOWN}"
fi

# --- Requête 2 : Statistiques des nœuds (_nodes/stats) pour heap ---
heap_pct=0
reponse_nodes=$(timeout "${TIMEOUT}" curl -s "${options_auth[@]}" \
    -H "Content-Type: application/json" \
    --connect-timeout "${TIMEOUT}" \
    "${url_base}/_nodes/stats/jvm" 2>/dev/null)

if [[ -n "${reponse_nodes}" ]]; then
    # Calcul du pourcentage heap du nœud le plus chargé
    heap_pct=$(echo "${reponse_nodes}" | jq -r \
        '[.nodes[].jvm.mem.heap_used_percent] | max // empty' 2>/dev/null)
    heap_pct=${heap_pct:-0}
fi

# --- Perfdata ---
perfdata="'shards_unassigned'=${shards_non_assignes} 'nodes'=${nb_noeuds} 'heap_pct'=${heap_pct}%;80;95"

# --- Évaluation du statut du cluster ---
case "${statut_cluster}" in
    "green")
        if (( heap_pct >= 95 )); then
            echo "CRITICAL - Cluster ${statut_cluster} mais mémoire JVM à ${heap_pct}% sur un nœud | ${perfdata}"
            exit "${CRITICAL}"
        elif (( heap_pct >= 80 )); then
            echo "WARNING - Cluster ${statut_cluster} mais mémoire JVM à ${heap_pct}% sur un nœud | ${perfdata}"
            exit "${WARNING}"
        fi
        echo "OK - Cluster ${statut_cluster} — Nœuds: ${nb_noeuds}, Shards non assignés: ${shards_non_assignes}, Heap: ${heap_pct}% | ${perfdata}"
        exit "${OK}"
        ;;
    "yellow")
        echo "WARNING - Cluster ${statut_cluster} — Nœuds: ${nb_noeuds}, Shards non assignés: ${shards_non_assignes} (réplication incomplète), Heap: ${heap_pct}% | ${perfdata}"
        exit "${WARNING}"
        ;;
    "red")
        echo "CRITICAL - Cluster ${statut_cluster} — Nœuds: ${nb_noeuds}, Shards non assignés: ${shards_non_assignes} (données inaccessibles !), Heap: ${heap_pct}% | ${perfdata}"
        exit "${CRITICAL}"
        ;;
    *)
        echo "UNKNOWN - Statut cluster inconnu : '${statut_cluster}' | ${perfdata}"
        exit "${UNKNOWN}"
        ;;
esac
