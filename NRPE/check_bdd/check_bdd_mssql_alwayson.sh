#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mssql_alwayson.sh
# Description : Supervise un groupe de disponibilité SQL Server AlwaysOn :
#               état de synchronisation des réplicas, santé du groupe, retard
#               de redo et bases non synchronisées
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_mssql_alwayson.sh -H <hote> -u <utilisateur> -p <motdepasse>
#               -m <sante|synchronisation|retard> [-P <port>] [-g <groupe>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
port="1433"
utilisateur=""
motdepasse=""
mode=""
groupe=""
seuil_warning=""
seuil_critical=""
libelle=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <hote> -u <utilisateur> -p <motdepasse> -m <mode> [options]

  -H  Serveur SQL Server (obligatoire)
  -u  Utilisateur (obligatoire)
  -p  Mot de passe (obligatoire)
  -m  Mode (obligatoire) :
        sante           état de santé synthétique des réplicas du groupe
        synchronisation bases non synchronisées ou non connectées
        retard          retard de reprise (redo queue), en Ko
  -P  Port (défaut 1433)
  -g  Restreindre à ce groupe de disponibilité
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Prérequis : sqlcmd (paquet mssql-tools) dans le PATH.
AIDE
}

while getopts "H:P:u:p:m:g:w:c:l:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        P) port="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        p) motdepasse="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        g) groupe="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$hote"        ]] && { echo "UNKNOWN - Serveur manquant (-H)";     exit $UNKNOWN; }
[[ -z "$utilisateur" ]] && { echo "UNKNOWN - Utilisateur manquant (-u)"; exit $UNKNOWN; }
[[ -z "$motdepasse"  ]] && { echo "UNKNOWN - Mot de passe manquant (-p)"; exit $UNKNOWN; }
[[ -z "$mode"        ]] && { echo "UNKNOWN - Mode manquant (-m)";        exit $UNKNOWN; }
sqlcmd=""
for candidat in sqlcmd /opt/mssql-tools18/bin/sqlcmd /opt/mssql-tools/bin/sqlcmd; do
    command -v "$candidat" >/dev/null 2>&1 && { sqlcmd=$candidat; break; }
done
[[ -n "$sqlcmd" ]] || { echo "UNKNOWN - sqlcmd introuvable (paquet mssql-tools)"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="AlwaysOn"

filtre_groupe=""
filtre_bases=""
if [[ -n "$groupe" ]]; then
    filtre_groupe="AND ag.name = '${groupe}'"
    filtre_bases="group_id IN (SELECT group_id FROM sys.availability_groups WHERE name = '${groupe}')"
fi

# Exécute une requête T-SQL et retourne les lignes de données, colonnes séparées par |
interroger() {
    SQLCMDPASSWORD="$motdepasse" timeout "$delai" "$sqlcmd" -C -S "${hote},${port}" -U "$utilisateur" \
        -h -1 -W -s "|" -Q "SET NOCOUNT ON; $1" 2>&1
}

verifier_sortie() {
    local sortie="$1" code="$2"
    if [[ $code -eq 124 ]]; then
        echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL
    fi
    if [[ $code -ne 0 ]] || echo "$sortie" | grep -qiE 'login failed|cannot open|error:|Sqlcmd:'; then
        echo "CRITICAL - ${libelle} : connexion impossible ($(echo "$sortie" | grep -v '^$' | head -1 | cut -c1-140))"
        exit $CRITICAL
    fi
}

case "$mode" in
    sante)
        sortie=$(interroger "
            SELECT ag.name + '|' + ar.replica_server_name + '|' +
                   ISNULL(ars.synchronization_health_desc,'INCONNU') + '|' +
                   ISNULL(ars.role_desc,'INCONNU') + '|' + ISNULL(ars.connected_state_desc,'INCONNU')
              FROM sys.availability_groups ag
              JOIN sys.availability_replicas ar ON ar.group_id = ag.group_id
              LEFT JOIN sys.dm_hadr_availability_replica_states ars ON ars.replica_id = ar.replica_id
             WHERE 1=1 ${filtre_groupe};")
        verifier_sortie "$sortie" $?

        lignes=$(echo "$sortie" | grep -E '\|.*\|.*\|')
        [[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucun groupe de disponibilité trouvé"; exit $UNKNOWN; }

        total=0; degrades=""; deconnectes=""
        while IFS='|' read -r nom_groupe replica sante role connexion; do
            [[ -z "$replica" ]] && continue
            total=$((total + 1))
            sante=$(echo "$sante" | tr -d ' ')
            connexion=$(echo "$connexion" | tr -d ' ')
            [[ "$sante" != "HEALTHY" ]] && degrades+="${replica}(${sante}) "
            [[ "$connexion" == "DISCONNECTED" ]] && deconnectes+="${replica} "
        done <<< "$lignes"

        perfdata="'replicas'=${total};;;0 'replicas_degrades'=$(echo "$degrades" | wc -w);;;0"
        if [[ -n "$deconnectes" ]]; then
            echo "CRITICAL - ${libelle} : réplica(s) déconnecté(s) : ${deconnectes}| ${perfdata}"
            exit $CRITICAL
        fi
        if [[ -n "$degrades" ]]; then
            echo "CRITICAL - ${libelle} : santé dégradée : ${degrades}| ${perfdata}"
            exit $CRITICAL
        fi
        echo "OK - ${libelle} : ${total} réplica(s), tous sains et connectés | ${perfdata}"
        exit $OK
        ;;

    synchronisation)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        sortie=$(interroger "
            SELECT CAST(COUNT(*) AS VARCHAR) + '|' +
                   CAST(SUM(CASE WHEN drs.synchronization_state_desc <> 'SYNCHRONIZED'
                                  AND drs.synchronization_state_desc <> 'SYNCHRONIZING' THEN 1 ELSE 0 END) AS VARCHAR) + '|' +
                   ISNULL(STUFF((SELECT ' ' + DB_NAME(drs2.database_id)
                                   FROM sys.dm_hadr_database_replica_states drs2
                                  WHERE drs2.synchronization_state_desc NOT IN ('SYNCHRONIZED','SYNCHRONIZING')${filtre_bases:+ AND drs2.${filtre_bases}}
                                    FOR XML PATH('')), 1, 1, ''), '')
              FROM sys.dm_hadr_database_replica_states drs${filtre_bases:+ WHERE drs.${filtre_bases}};")
        verifier_sortie "$sortie" $?
        ligne=$(echo "$sortie" | grep -E '^[0-9]+\|' | head -1)
        IFS='|' read -r total desynchronisees noms <<< "$ligne"

        [[ -z "$total" || "$total" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucune base dans un groupe de disponibilité"; exit $UNKNOWN; }
        perfdata="'bases_desynchronisees'=${desynchronisees:-0};${seuil_warning};${seuil_critical};0 'bases'=${total};;;0"

        if [[ "${desynchronisees:-0}" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${desynchronisees}/${total} base(s) non synchronisée(s) (${noms}) | ${perfdata}"; exit $CRITICAL
        elif [[ "${desynchronisees:-0}" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${desynchronisees}/${total} base(s) non synchronisée(s) (${noms}) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} base(s) synchronisée(s) | ${perfdata}"
        exit $OK
        ;;

    retard)
        [[ -z "$seuil_warning"  ]] && seuil_warning=10240
        [[ -z "$seuil_critical" ]] && seuil_critical=102400
        sortie=$(interroger "
            SELECT CAST(ISNULL(MAX(drs.redo_queue_size),0) AS VARCHAR) + '|' +
                   CAST(ISNULL(MAX(drs.log_send_queue_size),0) AS VARCHAR)
              FROM sys.dm_hadr_database_replica_states drs${filtre_bases:+ WHERE drs.${filtre_bases}};")
        verifier_sortie "$sortie" $?
        ligne=$(echo "$sortie" | grep -E '^[0-9]+\|' | head -1)
        IFS='|' read -r redo envoi <<< "$ligne"
        [[ -z "$redo" ]] && { echo "UNKNOWN - ${libelle} : files de reprise illisibles"; exit $UNKNOWN; }

        perfdata="'file_redo'=${redo}KB;${seuil_warning};${seuil_critical};0 'file_envoi'=${envoi:-0}KB;;;0"
        if [[ "$redo" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${redo} Ko en attente de reprise | ${perfdata}"; exit $CRITICAL
        elif [[ "$redo" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${redo} Ko en attente de reprise | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${redo} Ko en attente de reprise, ${envoi:-0} Ko en attente d'envoi | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (sante, synchronisation, retard)"
        exit $UNKNOWN
        ;;
esac
