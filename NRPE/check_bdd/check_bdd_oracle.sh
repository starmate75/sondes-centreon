#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_oracle.sh
# Description : Supervise une instance Oracle via sqlplus : occupation des
#               tablespaces, sessions par rapport au maximum, état des jobs
#               planifiés et espace de la zone de récupération rapide
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_oracle.sh -C <chaine_connexion> -m <tablespaces|sessions|jobs|fra|etat>
#               [-T <tablespace>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEPARATEUR="|#|"

chaine=""
mode=""
tablespace=""
seuil_warning=""
seuil_critical=""
libelle=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -C <chaine_connexion> -m <mode> [options]

  -C  Chaîne de connexion sqlplus, ex: 'user/motdepasse@//serveur:1521/SERVICE'
      ou '/ as sysdba' en local (obligatoire)
  -m  Mode (obligatoire) :
        tablespaces occupation du tablespace le plus rempli, en pourcentage
        sessions    sessions ouvertes rapportées au paramètre sessions
        jobs        jobs planifiés en échec sur les dernières 24 heures
        fra         occupation de la zone de récupération rapide (FRA)
        etat        instance ouverte et base montée
  -T  Restreindre au tablespace indiqué (mode tablespaces)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Prérequis : client Oracle instantclient et sqlplus dans le PATH.
AIDE
}

while getopts "C:m:T:w:c:l:t:h" opt; do
    case $opt in
        C) chaine="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        T) tablespace="$OPTARG" ;;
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

# Exécute une requête et retourne les lignes de données, colonnes séparées par |#|
interroger() {
    local requete="$1"
    timeout "$delai" sqlplus -S -L "$chaine" <<SQL 2>&1
SET HEADING OFF FEEDBACK OFF PAGESIZE 0 LINESIZE 32767 TRIMSPOOL ON ECHO OFF VERIFY OFF
WHENEVER SQLERROR EXIT 1
ALTER SESSION SET NLS_NUMERIC_CHARACTERS = '. ';
${requete}
EXIT
SQL
}

# Compare une valeur à un seuil, seuil vide = jamais atteint
depasse() {
    local v="$1" s="$2"
    [[ -z "$s" ]] && return 1
    awk -v v="$v" -v s="$s" 'BEGIN { exit !(v >= s) }'
}

# Rejette une sortie contenant une erreur Oracle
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

case "$mode" in
    etat)
        [[ -z "$libelle" ]] && libelle="Instance Oracle"
        sortie=$(interroger "SELECT status || '${SEPARATEUR}' || database_status || '${SEPARATEUR}' || instance_name FROM v\$instance;")
        verifier_sortie "$sortie" $?
        ligne=$(echo "$sortie" | grep -F "$SEPARATEUR" | head -1)
        IFS='|' read -r statut statut_base nom <<< "${ligne//${SEPARATEUR}/|}"
        statut=$(echo "$statut" | tr -d ' ')
        statut_base=$(echo "$statut_base" | tr -d ' ')
        nom=$(echo "$nom" | tr -d ' ')

        if [[ "$statut" == "OPEN" && "$statut_base" == "ACTIVE" ]]; then
            echo "OK - ${libelle} : ${nom} ouverte et active | 'disponible'=1;;;0;1"
            exit $OK
        fi
        echo "CRITICAL - ${libelle} : ${nom:-?} en état ${statut:-?}/${statut_base:-?} | 'disponible'=0;;;0;1"
        exit $CRITICAL
        ;;

    tablespaces)
        [[ -z "$libelle" ]] && libelle="Tablespaces Oracle"
        [[ -z "$seuil_warning"  ]] && seuil_warning=85
        [[ -z "$seuil_critical" ]] && seuil_critical=95
        filtre=""
        [[ -n "$tablespace" ]] && filtre="AND d.tablespace_name = UPPER('${tablespace}')"

        # On raisonne sur la taille maximale atteignable (autoextend inclus)
        sortie=$(interroger "
            SELECT d.tablespace_name || '${SEPARATEUR}' ||
                   ROUND(((SELECT NVL(SUM(f.bytes),0) FROM dba_data_files f WHERE f.tablespace_name = d.tablespace_name)
                          - (SELECT NVL(SUM(s.bytes),0) FROM dba_free_space s WHERE s.tablespace_name = d.tablespace_name))
                         * 100
                         / GREATEST((SELECT NVL(SUM(GREATEST(f2.bytes, DECODE(f2.autoextensible,'YES',f2.maxbytes,f2.bytes))),0)
                                     FROM dba_data_files f2 WHERE f2.tablespace_name = d.tablespace_name), 1), 1)
              FROM dba_tablespaces d
             WHERE d.contents != 'TEMPORARY' ${filtre}
             ORDER BY 1;")
        verifier_sortie "$sortie" $?

        lignes=$(echo "$sortie" | grep -F "$SEPARATEUR")
        [[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucun tablespace retourné"; exit $UNKNOWN; }

        pire_nom=""
        pire_taux=0
        perfdata=""
        nombre=0
        while IFS= read -r ligne; do
            nom=$(echo "${ligne%%${SEPARATEUR}*}" | tr -d ' ')
            taux=$(echo "${ligne##*${SEPARATEUR}}" | tr -d ' ')
            [[ -z "$nom" || -z "$taux" ]] && continue
            nombre=$((nombre + 1))
            perfdata+="'${nom}'=${taux}%;${seuil_warning};${seuil_critical};0;100 "
            if awk -v a="$taux" -v b="$pire_taux" 'BEGIN{ exit !(a > b) }'; then
                pire_taux="$taux"; pire_nom="$nom"
            fi
        done <<< "$lignes"

        if depasse "$pire_taux" "$seuil_critical"; then
            echo "CRITICAL - ${libelle} : ${pire_nom} à ${pire_taux}% | ${perfdata}"; exit $CRITICAL
        elif depasse "$pire_taux" "$seuil_warning"; then
            echo "WARNING - ${libelle} : ${pire_nom} à ${pire_taux}% | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${nombre} tablespace(s), plus rempli ${pire_nom} à ${pire_taux}% | ${perfdata}"
        exit $OK
        ;;

    sessions)
        [[ -z "$libelle" ]] && libelle="Sessions Oracle"
        [[ -z "$seuil_warning"  ]] && seuil_warning=80
        [[ -z "$seuil_critical" ]] && seuil_critical=90
        sortie=$(interroger "
            SELECT (SELECT COUNT(*) FROM v\$session) || '${SEPARATEUR}' ||
                   (SELECT value FROM v\$parameter WHERE name = 'sessions') || '${SEPARATEUR}' ||
                   (SELECT COUNT(*) FROM v\$session WHERE status = 'ACTIVE') FROM dual;")
        verifier_sortie "$sortie" $?
        ligne=$(echo "$sortie" | grep -F "$SEPARATEUR" | head -1)
        IFS='|' read -r ouvertes maximum actives <<< "${ligne//${SEPARATEUR}/|}"
        ouvertes=$(echo "$ouvertes" | tr -d ' '); maximum=$(echo "$maximum" | tr -d ' '); actives=$(echo "$actives" | tr -d ' ')
        [[ -z "$maximum" || "$maximum" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : paramètre sessions illisible"; exit $UNKNOWN; }

        taux=$(awk -v a="$ouvertes" -v m="$maximum" 'BEGIN{ printf "%.1f", a*100/m }')
        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'sessions'=${ouvertes};;;0;${maximum} 'sessions_actives'=${actives};;;0"

        if depasse "$taux" "$seuil_critical"; then
            echo "CRITICAL - ${libelle} : ${taux}% (${ouvertes}/${maximum}) | ${perfdata}"; exit $CRITICAL
        elif depasse "$taux" "$seuil_warning"; then
            echo "WARNING - ${libelle} : ${taux}% (${ouvertes}/${maximum}) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${taux}% (${ouvertes}/${maximum}), ${actives} active(s) | ${perfdata}"
        exit $OK
        ;;

    jobs)
        [[ -z "$libelle" ]] && libelle="Jobs Oracle"
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=5
        sortie=$(interroger "
            SELECT COUNT(*) || '${SEPARATEUR}' || NVL(LISTAGG(job_name, ' ') WITHIN GROUP (ORDER BY job_name), '')
              FROM dba_scheduler_job_run_details
             WHERE status != 'SUCCEEDED' AND actual_start_date > SYSDATE - 1;")
        verifier_sortie "$sortie" $?
        ligne=$(echo "$sortie" | grep -F "$SEPARATEUR" | head -1)
        nombre=$(echo "${ligne%%${SEPARATEUR}*}" | tr -d ' ')
        noms=$(echo "${ligne##*${SEPARATEUR}}" | cut -c1-140)
        [[ "$nombre" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - ${libelle} : historique des jobs illisible"; exit $UNKNOWN; }

        perfdata="'jobs_echec'=${nombre};${seuil_warning};${seuil_critical};0"
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre} job(s) en échec sur 24h (${noms}) | ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre} job(s) en échec sur 24h (${noms}) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : aucun job en échec sur 24h | ${perfdata}"
        exit $OK
        ;;

    fra)
        [[ -z "$libelle" ]] && libelle="FRA Oracle"
        [[ -z "$seuil_warning"  ]] && seuil_warning=80
        [[ -z "$seuil_critical" ]] && seuil_critical=90
        sortie=$(interroger "
            SELECT ROUND(SUM(percent_space_used), 1) || '${SEPARATEUR}' ||
                   ROUND(MAX(space_limit)/1073741824, 1)
              FROM v\$flash_recovery_area_usage, v\$recovery_file_dest;")
        verifier_sortie "$sortie" $?
        ligne=$(echo "$sortie" | grep -F "$SEPARATEUR" | head -1)
        IFS='|' read -r taux limite_go <<< "${ligne//${SEPARATEUR}/|}"
        taux=$(echo "$taux" | tr -d ' '); limite_go=$(echo "$limite_go" | tr -d ' ')
        [[ -z "$taux" ]] && { echo "UNKNOWN - ${libelle} : zone de récupération non configurée"; exit $UNKNOWN; }

        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'taille'=${limite_go}GB;;;0"
        # Une FRA pleine bloque l'archivage et fige la base
        if depasse "$taux" "$seuil_critical"; then
            echo "CRITICAL - ${libelle} : ${taux}% de ${limite_go} Go utilisés, risque d'arrêt de l'archivage | ${perfdata}"; exit $CRITICAL
        elif depasse "$taux" "$seuil_warning"; then
            echo "WARNING - ${libelle} : ${taux}% de ${limite_go} Go utilisés | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${taux}% de ${limite_go} Go utilisés | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (tablespaces, sessions, jobs, fra, etat)"
        exit $UNKNOWN
        ;;
esac
