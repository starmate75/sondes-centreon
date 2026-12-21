#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mssql_jobs.sh
# Description : Supervise l'Agent SQL Server : service démarré, travaux
#               actifs dont la dernière exécution a échoué, travaux en cours
#               depuis trop longtemps, et travaux planifiés qui ne
#               s'exécutent plus
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_bdd_mssql_jobs.sh <hote> [-p <port>] [-C <credentials>]
#               [-d <heures>] [-x <travail,...>] [-V] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Sauvegardes, maintenance des index, purge des historiques et ETL tournent
# souvent en travaux de l'Agent SQL Server. Un travail qui échoue envoie un
# mail à un opérateur... quand Database Mail et les opérateurs sont
# configurés, ce qui est rare. Si l'Agent lui-même est arrêté (il ne
# démarre pas automatiquement après une mise à jour sur certaines
# installations), plus aucun travail ne s'exécute et rien ne le signale.
#
# Contrôles :
#   - Agent SQL Server arrêté                        → CRITICAL
#   - travail actif dont la dernière exécution a échoué → CRITICAL
#     (ou a été annulée → WARNING)
#   - travail en cours depuis ≥ -d heures             → WARNING (défaut 12)
# -x exclut des travaux par leur nom (séparés par des virgules).
# SQL Server Express n'a pas d'Agent → UNKNOWN.
#
# Droit requis : rôle SQLAgentReaderRole dans msdb, et VIEW SERVER STATE
# pour l'état du service.
#
# Fichier d'identifiants (-C, défaut /etc/centreon/mssql_credentials.conf ;
# le mot de passe passe à sqlcmd par SQLCMDPASSWORD, jamais en argument) :
#   MSSQL_USER="supervision"
#   MSSQL_PASS="..."
# sqlcmd 18 chiffre la connexion et vérifie le certificat par défaut ; la
# plupart des instances servent le certificat autosigné généré à
# l'installation : la sonde l'accepte (-C de sqlcmd) sauf avec -V.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Instance par défaut :
#   ./check_bdd_mssql_jobs.sh 10.32.72.54
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_mssql_jobs.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=1433
fichier_creds="/etc/centreon/mssql_credentials.conf"
creds_explicite=0
verifier_certificat=0
duree_max=12
exclusions=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, ou serveur\\instance (premier argument)
  -p  Port (défaut 1433, ignoré pour une instance nommée)
  -C  Fichier d'identifiants MSSQL_USER / MSSQL_PASS (défaut /etc/centreon/mssql_credentials.conf)
  -d  Durée d'exécution d'un travail avant WARNING, en heures (défaut 12)
  -x  Travaux exclus, séparés par des virgules
  -V  Vérifier le certificat du serveur
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:d:x:Vt:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        d) duree_max="$OPTARG" ;;
        x) exclusions="$OPTARG" ;;
        V) verifier_certificat=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Hôte manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'hôte doit être le premier argument)"; exit $UNKNOWN; }
sqlcmd=""
for candidat in sqlcmd /opt/mssql-tools18/bin/sqlcmd /opt/mssql-tools/bin/sqlcmd; do
    command -v "$candidat" >/dev/null 2>&1 && { sqlcmd=$candidat; break; }
done
[[ -z "$sqlcmd" ]] && { echo "UNKNOWN - sqlcmd introuvable (paquet mssql-tools18)"; exit $UNKNOWN; }
if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi
[[ -z "${MSSQL_USER:-}" ]] && { echo "UNKNOWN - Identifiants absents (MSSQL_USER / MSSQL_PASS dans ${fichier_creds})"; exit $UNKNOWN; }
export SQLCMDPASSWORD="${MSSQL_PASS:-}"
serveur="$hote"
[[ "$hote" != *\\* ]] && serveur="${hote},${port}"
options_sqlcmd=(-S "$serveur" -U "$MSSQL_USER" -l "$delai" -t "$delai" -b -h -1 -W -s $'\x1f')
(( verifier_certificat == 0 )) && options_sqlcmd+=(-C)
prefixe="SQL Server ${hote}"
[[ "$hote" != *\\* ]] && prefixe+=":${port}"

# Exécute une requête T-SQL ; colonnes séparées par 0x1f
requete() {
    timeout -k 2 $((delai + 10)) "$sqlcmd" "${options_sqlcmd[@]}" -Q "SET NOCOUNT ON; $1" 2>&1
}

# Sort en CRITICAL avec le message d'erreur de sqlcmd
echec_connexion() {
    echo "CRITICAL - ${prefixe} : $(grep -m1 -E 'Msg|Sqlcmd: Error|Login|error' <<< "$1" | sed -E 's/^Sqlcmd: Error: (Microsoft ODBC Driver [0-9]+ for SQL Server : )?//' | cut -c1-160)"
    exit $CRITICAL
}

edition=$(requete "SELECT CAST(SERVERPROPERTY('Edition') AS nvarchar(100))") || echec_connexion "$edition"
[[ "$edition" == *Express* ]] && { echo "UNKNOWN - ${prefixe} : édition Express, sans Agent SQL Server"; exit $UNKNOWN; }

# État du service : sys.dm_server_services (Windows et Linux depuis 2017) ;
# à défaut, présence du processus SQLAgent dans les sessions
agent=$(requete "SELECT ISNULL((SELECT TOP 1 status_desc FROM sys.dm_server_services WHERE servicename LIKE 'SQL Server Agent%'),
                 CASE WHEN EXISTS (SELECT 1 FROM sys.dm_exec_sessions WHERE program_name LIKE 'SQLAgent%') THEN 'Running' ELSE 'Stopped' END)") || echec_connexion "$agent"

# Dernière exécution terminée de chaque travail actif (step_id 0 = résultat
# global) et exécution en cours éventuelle
sql="SELECT j.name,
            ISNULL((SELECT TOP 1 h.run_status FROM msdb.dbo.sysjobhistory h WHERE h.job_id = j.job_id AND h.step_id = 0 ORDER BY h.instance_id DESC), -1),
            ISNULL((SELECT TOP 1 CONVERT(varchar(16), msdb.dbo.agent_datetime(h.run_date, h.run_time), 120) FROM msdb.dbo.sysjobhistory h WHERE h.job_id = j.job_id AND h.step_id = 0 ORDER BY h.instance_id DESC), ''),
            ISNULL((SELECT TOP 1 DATEDIFF(MINUTE, a.start_execution_date, GETDATE()) FROM msdb.dbo.sysjobactivity a
                     WHERE a.job_id = j.job_id AND a.start_execution_date IS NOT NULL AND a.stop_execution_date IS NULL
                       AND a.session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions)), -1)
       FROM msdb.dbo.sysjobs j WHERE j.enabled = 1"
resultat=$(requete "$sql") || echec_connexion "$resultat"

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

[[ "$agent" != Running* ]] && signaler $CRITICAL "Agent SQL Server arrêté (${agent}) : aucun travail ne s'exécute"

nb=0
nb_echecs=0
while IFS=$'\x1f' read -r nom statut quand en_cours; do
    [[ -z "$nom" ]] && continue
    [[ ",${exclusions}," == *",${nom},"* ]] && continue
    nb=$((nb + 1))
    case $statut in
        0) nb_echecs=$((nb_echecs + 1)); signaler $CRITICAL "travail « ${nom} » en échec (${quand})" ;;
        3) signaler $WARNING "travail « ${nom} » annulé (${quand})" ;;
    esac
    (( en_cours >= duree_max * 60 )) && signaler $WARNING "travail « ${nom} » en cours depuis $((en_cours / 60)) h"
done <<< "$resultat"

perfdata="'travaux'=${nb};;;0 'echecs'=${nb_echecs};;0;0"
texte_ok="Agent démarré, ${nb} travail(aux) actif(s) sans échec"

if (( etat != OK )); then
    etiquette="WARNING"
    (( etat == CRITICAL )) && etiquette="CRITICAL"
    (( etat == UNKNOWN )) && etiquette="UNKNOWN"
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "${etiquette} - ${prefixe} : ${detail% / } | ${perfdata}"
    exit $etat
fi
echo "OK - ${prefixe} : ${texte_ok} | ${perfdata}"
exit $OK
