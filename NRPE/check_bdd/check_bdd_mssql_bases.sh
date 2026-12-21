#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mssql_bases.sh
# Description : Contrôle la santé des bases d'une instance SQL Server : état
#               (SUSPECT, RECOVERY_PENDING, EMERGENCY), pages suspectes
#               enregistrées dans msdb, remplissage du journal et ce qui
#               empêche sa réutilisation, et vérification des pages
#               (PAGE_VERIFY)
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_bdd_mssql_bases.sh <hote> [-p <port>] [-C <credentials>]
#               [-w <%>] [-c <%>] [-V] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Contrôles :
#   - base SUSPECT, RECOVERY_PENDING ou EMERGENCY        → CRITICAL
#     (fichier manquant ou corrompu au démarrage : la base est inaccessible)
#   - base OFFLINE                                        → WARNING (souvent volontaire)
#   - base RESTORING hors réplica AlwaysOn ou log shipping → indiquée
#   - pages suspectes dans msdb.dbo.suspect_pages
#     (erreurs 823, 824 ou de somme de contrôle)          → CRITICAL
#   - journal rempli à ≥ -w / -c %                        (défaut 80 / 90), avec
#     log_reuse_wait_desc : LOG_BACKUP (pas de sauvegarde du journal),
#     ACTIVE_TRANSACTION (transaction ouverte), AVAILABILITY_REPLICA
#     (réplica en retard), REPLICATION (lecteur de journal arrêté)...
#   - PAGE_VERIFY différent de CHECKSUM                   → WARNING
#     (base migrée d'une ancienne version : la corruption n'est plus
#     détectée à la lecture)
#
# Droit requis : VIEW SERVER STATE, VIEW ANY DATABASE et SELECT sur
# msdb.dbo.suspect_pages.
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
#   ./check_bdd_mssql_bases.sh 10.32.72.54
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_mssql_bases.sh $HOSTADDRESS$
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
seuil_warning=80
seuil_critical=90
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, ou serveur\\instance (premier argument)
  -p  Port (défaut 1433, ignoré pour une instance nommée)
  -C  Fichier d'identifiants MSSQL_USER / MSSQL_PASS (défaut /etc/centreon/mssql_credentials.conf)
  -w  Remplissage du journal avant WARNING, en % (défaut 80)
  -c  Remplissage du journal avant CRITICAL, en % (défaut 90)
  -V  Vérifier le certificat du serveur
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:w:c:Vt:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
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

# Une ligne par base : nom, état, réutilisation du journal, vérification des
# pages, journal utilisé en %, réplica AlwaysOn ou non. DBCC SQLPERF lit le
# remplissage du journal de toutes les bases sans USE.
sql="DECLARE @j TABLE (base sysname, taille float, pct float, statut int);
     INSERT INTO @j EXEC ('DBCC SQLPERF(LOGSPACE) WITH NO_INFOMSGS');
     SELECT d.name, d.state_desc, d.log_reuse_wait_desc, d.page_verify_option_desc,
            ISNULL(CAST(j.pct AS int), -1), CASE WHEN d.replica_id IS NULL THEN 0 ELSE 1 END
       FROM sys.databases d LEFT JOIN @j j ON j.base = d.name
      WHERE d.source_database_id IS NULL"
resultat=$(requete "$sql") || echec_connexion "$resultat"
pages=$(requete "SELECT COUNT(*), ISNULL(MAX(DB_NAME(database_id)), ''), ISNULL(CONVERT(varchar(16), MAX(last_update_date), 120), '') FROM msdb.dbo.suspect_pages WHERE event_type IN (1, 2, 3)") || echec_connexion "$pages"

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

nb=0
journal_max=0
while IFS=$'\x1f' read -r nom etat_base attente verification journal replica; do
    [[ -z "$nom" ]] && continue
    nb=$((nb + 1))
    case $etat_base in
        ONLINE) ;;
        OFFLINE) signaler $WARNING "${nom} hors ligne (OFFLINE)" ;;
        RESTORING) (( replica == 0 )) && signaler $WARNING "${nom} en cours de restauration (RESTORING)" ;;
        RECOVERING) signaler $WARNING "${nom} en récupération (RECOVERING)" ;;
        *) signaler $CRITICAL "${nom} en état ${etat_base} (inaccessible)" ;;
    esac
    [[ "$etat_base" != "ONLINE" ]] && continue
    [[ "$verification" != "CHECKSUM" && "$nom" != "tempdb" ]] && signaler $WARNING "${nom} : PAGE_VERIFY ${verification} (corruption non détectée à la lecture)"
    (( journal > journal_max )) && journal_max=$journal
    if (( journal >= seuil_critical )); then
        signaler $CRITICAL "journal de ${nom} plein à ${journal} % (attente : ${attente})"
    elif (( journal >= seuil_warning )); then
        signaler $WARNING "journal de ${nom} plein à ${journal} % (attente : ${attente})"
    fi
done <<< "$resultat"

IFS=$'\x1f' read -r nb_suspectes base_suspecte date_suspecte <<< "$pages"
(( nb_suspectes > 0 )) && signaler $CRITICAL "${nb_suspectes} page(s) suspecte(s) enregistrée(s), dernière dans ${base_suspecte} le ${date_suspecte} (lancer DBCC CHECKDB)"

perfdata="'bases'=${nb};;;0 'journal_max'=${journal_max}%;${seuil_warning};${seuil_critical};0;100 'pages_suspectes'=${nb_suspectes};;0;0"
texte_ok="${nb} base(s) en ligne, journal rempli à ${journal_max} % au plus, aucune page suspecte"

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
