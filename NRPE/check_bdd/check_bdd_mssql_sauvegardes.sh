#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mssql_sauvegardes.sh
# Description : Vérifie dans msdb les sauvegardes de chaque base SQL Server :
#               âge de la dernière sauvegarde de données (complète ou
#               différentielle), âge de la dernière sauvegarde du journal
#               pour les bases en mode de récupération FULL ou BULK_LOGGED,
#               et bases jamais sauvegardées
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_bdd_mssql_sauvegardes.sh <hote> [-p <port>]
#               [-C <credentials>] [-w <heures>] [-c <heures>] [-l <minutes>]
#               [-L <minutes>] [-x <base,...>] [-V] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une base en mode FULL sans sauvegarde du journal voit son fichier .ldf
# grossir jusqu'à remplir le disque (log_reuse_wait LOG_BACKUP) ; la
# restauration à un instant donné n'est possible que jusqu'à la dernière
# sauvegarde du journal réussie. msdb.dbo.backupset trace toutes les
# sauvegardes, quel que soit l'outil (plan de maintenance, Ola Hallengren,
# Veeam, Commvault) : la sonde ne dépend donc d'aucun d'eux.
#
# Contrôles par base en ligne, hors tempdb et bases -x :
#   - aucune sauvegarde de données                   → CRITICAL
#   - dernière sauvegarde de données ≥ -w / -c h     (défaut 26 / 50)
#   - FULL / BULK_LOGGED : dernière sauvegarde du
#     journal ≥ -l / -L min                          (défaut 120 / 360)
#   - FULL sans aucune sauvegarde du journal         → CRITICAL
#     (sauf model, en FULL par défaut sur toute instance, sans écriture)
# Les sauvegardes COPY_ONLY comptent pour les données (elles sont
# restaurables) ; sur un réplica AlwaysOn secondaire, msdb est local : poser
# la sonde sur chaque réplica ou utiliser -x pour les bases sauvegardées
# ailleurs.
#
# Droit requis : SELECT sur msdb.dbo.backupset et VIEW ANY DATABASE.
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
#   ./check_bdd_mssql_sauvegardes.sh 10.32.72.54
#
#   Instance nommée, journal toutes les 15 min :
#   ./check_bdd_mssql_sauvegardes.sh 'SQL01\PROD' -l 30 -L 60
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_mssql_sauvegardes.sh $HOSTADDRESS$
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
donnees_warning=26
donnees_critical=50
journal_warning=120
journal_critical=360
exclusions=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, ou serveur\\instance (premier argument)
  -p  Port (défaut 1433, ignoré pour une instance nommée)
  -C  Fichier d'identifiants MSSQL_USER / MSSQL_PASS (défaut /etc/centreon/mssql_credentials.conf)
  -w  Âge de la dernière sauvegarde de données avant WARNING, en heures (défaut 26)
  -c  Âge de la dernière sauvegarde de données avant CRITICAL, en heures (défaut 50)
  -l  Âge de la dernière sauvegarde du journal avant WARNING, en minutes (défaut 120)
  -L  Âge de la dernière sauvegarde du journal avant CRITICAL, en minutes (défaut 360)
  -x  Bases exclues, séparées par des virgules
  -V  Vérifier le certificat du serveur
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:w:c:l:L:x:Vt:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) donnees_warning="$OPTARG" ;;
        c) donnees_critical="$OPTARG" ;;
        l) journal_warning="$OPTARG" ;;
        L) journal_critical="$OPTARG" ;;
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

# Une ligne par base : nom, mode de récupération, minutes depuis la dernière
# sauvegarde de données (D complète, I différentielle) et du journal (L) ;
# -1 = jamais
sql="SELECT d.name, d.recovery_model_desc,
            ISNULL(DATEDIFF(MINUTE, MAX(CASE WHEN b.type IN ('D','I') THEN b.backup_finish_date END), GETDATE()), -1),
            ISNULL(DATEDIFF(MINUTE, MAX(CASE WHEN b.type = 'L' THEN b.backup_finish_date END), GETDATE()), -1)
       FROM sys.databases d
       LEFT JOIN msdb.dbo.backupset b ON b.database_name = d.name AND b.is_damaged = 0
      WHERE d.name <> 'tempdb' AND d.state_desc = 'ONLINE' AND d.is_read_only = 0 AND d.source_database_id IS NULL
      GROUP BY d.name, d.recovery_model_desc"
resultat=$(requete "$sql") || echec_connexion "$resultat"

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

nb=0
pire_donnees=0
pire_journal=0
while IFS=$'\x1f' read -r nom modele donnees journal; do
    [[ -z "$nom" ]] && continue
    [[ ",${exclusions}," == *",${nom},"* ]] && continue
    nb=$((nb + 1))
    if (( donnees < 0 )); then
        signaler $CRITICAL "${nom} : jamais sauvegardée"
    else
        heures=$((donnees / 60))
        (( heures > pire_donnees )) && pire_donnees=$heures
        if (( heures >= donnees_critical )); then
            signaler $CRITICAL "${nom} : dernière sauvegarde de données il y a ${heures} h"
        elif (( heures >= donnees_warning )); then
            signaler $WARNING "${nom} : dernière sauvegarde de données il y a ${heures} h"
        fi
    fi
    # model est en FULL par défaut mais ne reçoit presque aucune écriture :
    # son journal n'est pas exigé
    [[ "$modele" == "SIMPLE" || "$nom" == "model" ]] && continue
    if (( journal < 0 )); then
        (( donnees >= 0 )) && signaler $CRITICAL "${nom} en récupération ${modele} sans aucune sauvegarde du journal (le .ldf grossit sans fin)"
        continue
    fi
    (( journal > pire_journal )) && pire_journal=$journal
    if (( journal >= journal_critical )); then
        signaler $CRITICAL "${nom} : dernière sauvegarde du journal il y a ${journal} min"
    elif (( journal >= journal_warning )); then
        signaler $WARNING "${nom} : dernière sauvegarde du journal il y a ${journal} min"
    fi
done <<< "$resultat"

perfdata="'age_donnees'=${pire_donnees}h;${donnees_warning};${donnees_critical};0 'age_journal'=${pire_journal}min;${journal_warning};${journal_critical};0 'bases'=${nb};;;0"
texte_ok="${nb} base(s) sauvegardée(s), données il y a ${pire_donnees} h au plus, journal il y a ${pire_journal} min au plus"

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
