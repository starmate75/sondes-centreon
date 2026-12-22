#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_oracle_dataguard.sh
# Description : Supervise une configuration Oracle Data Guard : retard de
#               transport et d'application sur le standby, écart d'archives
#               entre primaire et secondaire, et erreurs de processus MRP
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_oracle_dataguard.sh -C <chaine_connexion>
#               -m <application|transport|archives|processus> [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEPARATEUR="|#|"

chaine=""
mode=""
seuil_warning=""
seuil_critical=""
libelle=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -C <chaine_connexion> -m <mode> [options]

  -C  Chaîne de connexion sqlplus, ex: 'sys/motdepasse@//standby:1521/SVC as sysdba' (obligatoire)
  -m  Mode (obligatoire) :
        application retard d'application des journaux, en secondes
        transport   retard de transport depuis le primaire, en secondes
        archives    écart de séquence entre journaux reçus et appliqués
        processus   présence du processus d'application MRP et rôle de la base
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

À exécuter sur le standby. Prérequis : sqlplus dans le PATH.
AIDE
}

while getopts "C:m:w:c:l:t:h" opt; do
    case $opt in
        C) chaine="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$chaine" ]] && { echo "UNKNOWN - Chaîne de connexion manquante (-C)"; exit $UNKNOWN; }
[[ -z "$mode"   ]] && { echo "UNKNOWN - Mode manquant (-m)"; exit $UNKNOWN; }
command -v sqlplus >/dev/null 2>&1 || { echo "UNKNOWN - sqlplus introuvable (instantclient absent)"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Data Guard"

interroger() {
    timeout "$delai" sqlplus -S -L "$chaine" <<SQL 2>&1
SET HEADING OFF FEEDBACK OFF PAGESIZE 0 LINESIZE 32767 TRIMSPOOL ON ECHO OFF VERIFY OFF
WHENEVER SQLERROR EXIT 1
ALTER SESSION SET NLS_NUMERIC_CHARACTERS = '. ';
$1
EXIT
SQL
}

verifier_sortie() {
    local sortie="$1" code="$2"
    if [[ $code -eq 124 ]]; then
        echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL
    fi
    if echo "$sortie" | grep -qE '^(ORA|TNS|SP2)-[0-9]+'; then
        echo "CRITICAL - ${libelle} : $(echo "$sortie" | grep -E '^(ORA|TNS|SP2)-[0-9]+' | head -1 | cut -c1-140)"
        exit $CRITICAL
    fi
    if [[ $code -ne 0 ]]; then
        echo "CRITICAL - ${libelle} : connexion impossible ($(echo "$sortie" | grep -v '^$' | head -1 | cut -c1-140))"
        exit $CRITICAL
    fi
}

# v$dataguard_stats exprime les retards en « +00 00:00:12 » : on convertit en secondes
convertir_en_secondes() {
    echo "$1" | awk '{
        gsub(/^\+/, "", $0)
        n = split($0, partie, " ")
        jours = (n > 1) ? partie[1] : 0
        heure = (n > 1) ? partie[2] : partie[1]
        split(heure, t, ":")
        print jours*86400 + t[1]*3600 + t[2]*60 + t[3]
    }'
}

case "$mode" in
    application|transport)
        [[ -z "$seuil_warning"  ]] && seuil_warning=300
        [[ -z "$seuil_critical" ]] && seuil_critical=900
        nom_metrique="apply lag"
        etiquette="retard d'application"
        if [[ "$mode" == "transport" ]]; then
            nom_metrique="transport lag"
            etiquette="retard de transport"
        fi

        sortie=$(interroger "SELECT value FROM v\$dataguard_stats WHERE name = '${nom_metrique}';")
        verifier_sortie "$sortie" $?
        brut=$(echo "$sortie" | grep -E '[0-9]+:[0-9]+:[0-9]+' | head -1 | tr -d '\r')

        if [[ -z "$brut" ]]; then
            echo "UNKNOWN - ${libelle} : ${etiquette} indisponible (Data Guard non configuré ou base non standby)"
            exit $UNKNOWN
        fi
        secondes=$(convertir_en_secondes "$brut")
        [[ -z "$secondes" ]] && { echo "UNKNOWN - ${libelle} : valeur illisible (${brut})"; exit $UNKNOWN; }

        perfdata="'retard'=${secondes}s;${seuil_warning};${seuil_critical};0"
        if [[ "$secondes" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${etiquette} de ${secondes}s | ${perfdata}"; exit $CRITICAL
        elif [[ "$secondes" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${etiquette} de ${secondes}s | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${etiquette} de ${secondes}s | ${perfdata}"
        exit $OK
        ;;

    archives)
        [[ -z "$seuil_warning"  ]] && seuil_warning=2
        [[ -z "$seuil_critical" ]] && seuil_critical=10
        sortie=$(interroger "
            SELECT * FROM (
              SELECT appliquee || '${SEPARATEUR}' || recue || '${SEPARATEUR}' || fil FROM (
                SELECT thread# AS fil, NVL(MAX(CASE WHEN applied = 'YES' THEN sequence# END), 0) AS appliquee, MAX(sequence#) AS recue
                  FROM v\$archived_log WHERE resetlogs_change# = (SELECT resetlogs_change# FROM v\$database)
                 GROUP BY thread#) ORDER BY recue - appliquee DESC)
             WHERE ROWNUM = 1;")
        verifier_sortie "$sortie" $?
        ligne=$(echo "$sortie" | grep -F "$SEPARATEUR" | head -1)
        IFS='|' read -r appliquee recue fil <<< "${ligne//${SEPARATEUR}/|}"
        appliquee=$(echo "$appliquee" | tr -d ' '); recue=$(echo "$recue" | tr -d ' '); fil=$(echo "$fil" | tr -d ' ')

        [[ -z "$recue" || "$recue" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun journal archivé"; exit $UNKNOWN; }
        ecart=$((recue - appliquee))

        perfdata="'ecart_sequences'=${ecart};${seuil_warning};${seuil_critical};0 'sequence_recue'=${recue};;;0 'sequence_appliquee'=${appliquee};;;0"
        if [[ "$ecart" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${ecart} séquence(s) reçues non appliquées (fil ${fil}) | ${perfdata}"; exit $CRITICAL
        elif [[ "$ecart" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${ecart} séquence(s) reçues non appliquées (fil ${fil}) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : séquence ${appliquee} appliquée sur ${recue} reçue(s) | ${perfdata}"
        exit $OK
        ;;

    processus)
        sortie=$(interroger "
            SELECT (SELECT database_role FROM v\$database) || '${SEPARATEUR}' ||
                   (SELECT COUNT(*) FROM v\$managed_standby WHERE process LIKE 'MRP%') || '${SEPARATEUR}' ||
                   (SELECT open_mode FROM v\$database) FROM dual;")
        verifier_sortie "$sortie" $?
        ligne=$(echo "$sortie" | grep -F "$SEPARATEUR" | head -1)
        IFS='|' read -r role mrp mode_ouverture <<< "${ligne//${SEPARATEUR}/|}"
        role=$(echo "$role" | sed 's/^ *//; s/ *$//')
        mrp=$(echo "$mrp" | tr -d ' ')
        mode_ouverture=$(echo "$mode_ouverture" | sed 's/^ *//; s/ *$//')

        perfdata="'processus_mrp'=${mrp:-0};;;0;1"
        if [[ "$role" != "PHYSICAL STANDBY" && "$role" != "LOGICAL STANDBY" ]]; then
            echo "UNKNOWN - ${libelle} : cette base a le rôle ${role:-inconnu}, la sonde s'exécute sur le standby"
            exit $UNKNOWN
        fi
        # Sans processus MRP, le standby reçoit les journaux mais ne les applique plus
        if [[ "${mrp:-0}" -eq 0 ]]; then
            echo "CRITICAL - ${libelle} : aucun processus MRP actif, l'application des journaux est arrêtée (${mode_ouverture}) | ${perfdata}"
            exit $CRITICAL
        fi
        echo "OK - ${libelle} : ${role} en ${mode_ouverture}, ${mrp} processus MRP actif | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (application, transport, archives, processus)"
        exit $UNKNOWN
        ;;
esac
