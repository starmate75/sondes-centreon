#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_centreon_purge.sh
# Description : Vérifie que la purge des données Centreon fait son travail :
#               ancienneté réelle des données conservées face à la rétention
#               configurée, et poids des tables historiques
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_centreon_purge.sh -m <retention|volume|croissance>
#               [-T <table>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly REPERTOIRE_CACHE="/var/cache/centreon"

mode="retention"
table="data_bin"
retention_forcee=""
seuil_warning=""
seuil_critical=""
libelle="Purge Centreon"
delai=45

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        retention  écart entre l'ancienneté des données et la rétention configurée (défaut)
        volume     poids des tables historiques, en Go
        croissance variation du poids depuis le passage précédent, en Mo/jour
  -T  Table analysée : data_bin (défaut), logs, comments
  -r  Rétention attendue en jours, si elle n'est pas renseignée dans Centreon
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 60)

À exécuter sur le serveur central. Lecture seule sur centreon_storage.
AIDE
}

while getopts "m:T:r:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        T) table="$OPTARG" ;;
        r) retention_forcee="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

client=""
for candidat in mariadb mysql; do
    command -v "$candidat" >/dev/null 2>&1 && { client="$candidat"; break; }
done
[[ -z "$client" ]] && { echo "UNKNOWN - Aucun client mysql/mariadb trouvé"; exit $UNKNOWN; }

interroger() {
    # Délai commun à toutes les requêtes : Centreon coupe la sonde à 60 s
    local reste=$(( delai - SECONDS ))
    timeout "$(( reste > 1 ? reste : 1 ))" "$client" -N -B -e "$1" 2>&1
}

# Poids de la table sur disque, index compris
poids_octets() {
    interroger "SELECT IFNULL(SUM(data_length + index_length), 0)
                  FROM information_schema.TABLES
                 WHERE table_schema = 'centreon_storage' AND table_name = '$1';"
}

case "$mode" in
    retention)
        [[ -z "$seuil_warning"  ]] && seuil_warning=7
        [[ -z "$seuil_critical" ]] && seuil_critical=30

        case "$table" in
            data_bin) colonne="ctime" ;;
            logs)     colonne="ctime" ;;
            comments) colonne="entry_time" ;;
            *) echo "UNKNOWN - Table non gérée : ${table} (data_bin, logs, comments)"; exit $UNKNOWN ;;
        esac

        # Centreon partitionne data_bin par jour : la plus ancienne partition donne
        # l'ancienneté instantanément, là où un MIN() balaie toute la table (~40 s)
        partition=$(interroger "
            SELECT MIN(partition_name)
              FROM information_schema.PARTITIONS
             WHERE table_schema = 'centreon_storage' AND table_name = '${table}'
               AND partition_name IS NOT NULL AND partition_name REGEXP '^p[0-9]{8}$';")

        if [[ "$partition" =~ ^p([0-9]{8})$ ]]; then
            date_partition="${BASH_REMATCH[1]}"
            plus_ancien=$(date -d "${date_partition:0:4}-${date_partition:4:2}-${date_partition:6:2}" +%s 2>/dev/null)
        else
            plus_ancien=$(interroger "SELECT IFNULL(MIN(${colonne}), 0) FROM centreon_storage.${table};")
        fi

        if ! [[ "$plus_ancien" =~ ^[0-9]+$ ]]; then
            echo "CRITICAL - ${libelle} : centreon_storage inaccessible ($(echo "$plus_ancien" | head -1 | cut -c1-120))"
            exit $CRITICAL
        fi
        [[ "$plus_ancien" -eq 0 ]] && { echo "OK - ${libelle} : table ${table} vide | 'anciennete'=0j;;;0"; exit $OK; }

        jours_donnees=$(( ($(date +%s) - plus_ancien) / 86400 ))

        # La rétention configurée vit dans les options de Centreon
        cle_option="len_storage_mysql"
        [[ "$table" == "logs" ]] && cle_option="len_storage_log"
        if [[ -n "$retention_forcee" ]]; then
            retention="$retention_forcee"
        else
            retention=$(interroger "SELECT value FROM centreon.options WHERE \\\`key\\\` = '${cle_option}';")
            [[ ! "$retention" =~ ^[0-9]+$ ]] && retention=""
        fi

        if [[ -z "$retention" || "$retention" -eq 0 ]]; then
            echo "UNKNOWN - ${libelle} : rétention non renseignée dans Centreon pour ${table} (la préciser avec -r), ${jours_donnees} jour(s) conservés"
            exit $UNKNOWN
        fi

        ecart=$(( jours_donnees - retention ))
        perfdata="'depassement'=${ecart}j;${seuil_warning};${seuil_critical};0 'anciennete'=${jours_donnees}j;;;0 'retention'=${retention}j;;;0"

        # Des données plus anciennes que la rétention signalent une purge qui ne tourne plus
        if [[ "$ecart" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${table} conserve ${jours_donnees}j pour ${retention}j configurés (+${ecart}j) | ${perfdata}"; exit $CRITICAL
        elif [[ "$ecart" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${table} conserve ${jours_donnees}j pour ${retention}j configurés (+${ecart}j) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${table} conserve ${jours_donnees}j pour ${retention}j configurés | ${perfdata}"
        exit $OK
        ;;

    volume)
        [[ -z "$seuil_warning"  ]] && seuil_warning=20
        [[ -z "$seuil_critical" ]] && seuil_critical=50
        octets=$(poids_octets "$table")
        if ! [[ "$octets" =~ ^[0-9]+$ ]]; then
            echo "CRITICAL - ${libelle} : centreon_storage inaccessible"
            exit $CRITICAL
        fi
        go=$(awk -v o="$octets" 'BEGIN{ printf "%.2f", o/1073741824 }')
        perfdata="'taille'=${go}GB;${seuil_warning};${seuil_critical};0"

        if awk -v v="$go" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : table ${table} de ${go} Go | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$go" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : table ${table} de ${go} Go | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : table ${table} de ${go} Go | ${perfdata}"
        exit $OK
        ;;

    croissance)
        [[ -z "$seuil_warning"  ]] && seuil_warning=500
        [[ -z "$seuil_critical" ]] && seuil_critical=2000
        octets=$(poids_octets "$table")
        if ! [[ "$octets" =~ ^[0-9]+$ ]]; then
            echo "CRITICAL - ${libelle} : centreon_storage inaccessible"
            exit $CRITICAL
        fi

        mkdir -p "$REPERTOIRE_CACHE" 2>/dev/null
        fichier_cache="${REPERTOIRE_CACHE}/purge_${table}.dat"
        maintenant=$(date +%s)
        if [[ -r "$fichier_cache" ]]; then
            read -r date_precedente octets_precedents < "$fichier_cache"
        fi
        echo "${maintenant} ${octets}" > "$fichier_cache" 2>/dev/null

        if [[ -z "${octets_precedents:-}" ]]; then
            echo "UNKNOWN - ${libelle} : première mesure, croissance disponible au prochain passage"
            exit $UNKNOWN
        fi
        ecart_temps=$((maintenant - date_precedente))
        [[ "$ecart_temps" -le 0 ]] && { echo "UNKNOWN - ${libelle} : intervalle nul entre deux mesures"; exit $UNKNOWN; }

        mo_par_jour=$(awk -v a="$octets" -v b="$octets_precedents" -v t="$ecart_temps" \
            'BEGIN{ printf "%.1f", (a-b)/1048576/(t/86400) }')
        perfdata="'croissance'=${mo_par_jour}MB;${seuil_warning};${seuil_critical};0"

        if awk -v v="$mo_par_jour" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${table} croît de ${mo_par_jour} Mo/jour | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$mo_par_jour" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${table} croît de ${mo_par_jour} Mo/jour | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${table} croît de ${mo_par_jour} Mo/jour | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (retention, volume, croissance)"
        exit $UNKNOWN
        ;;
esac
