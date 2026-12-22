#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kafka.sh
# Description : Supervise un cluster Kafka par ses outils en ligne de commande :
#               retard des groupes de consommateurs, partitions sans réplique
#               synchronisée et courtiers joignables
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_kafka.sh -m <retard|partitions|courtiers|topics>
#               [-b <courtiers>] [-g <groupe>] [-d <repertoire_bin>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="retard"
courtiers="localhost:9092"
groupe=""
repertoire_bin=""
seuil_warning=""
seuil_critical=""
libelle="Kafka"
delai=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        retard     retard cumulé d'un groupe de consommateurs (défaut)
        partitions partitions sans réplique synchronisée ou sans leader
        courtiers  courtiers joignables
        topics     nombre de topics publiés
  -b  Liste de courtiers (défaut localhost:9092)
  -g  Groupe de consommateurs (mode retard)
  -d  Répertoire des scripts Kafka si absents du PATH
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 50)
AIDE
}

while getopts "m:b:g:d:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        b) courtiers="$OPTARG" ;;
        g) groupe="$OPTARG" ;;
        d) repertoire_bin="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

# Les scripts Kafka portent l'extension .sh dans les archives officielles
trouver_outil() {
    local nom="$1"
    if [[ -n "$repertoire_bin" ]]; then
        [[ -x "${repertoire_bin}/${nom}.sh" ]] && { echo "${repertoire_bin}/${nom}.sh"; return; }
        [[ -x "${repertoire_bin}/${nom}"    ]] && { echo "${repertoire_bin}/${nom}";    return; }
    fi
    command -v "${nom}.sh" 2>/dev/null && return
    command -v "${nom}"    2>/dev/null && return
}

case "$mode" in
    retard)
        [[ -z "$groupe" ]] && { echo "UNKNOWN - Groupe de consommateurs manquant (-g)"; exit $UNKNOWN; }
        [[ -z "$seuil_warning"  ]] && seuil_warning=1000
        [[ -z "$seuil_critical" ]] && seuil_critical=10000
        outil=$(trouver_outil kafka-consumer-groups)
        [[ -z "$outil" ]] && { echo "UNKNOWN - kafka-consumer-groups introuvable (préciser -d)"; exit $UNKNOWN; }

        sortie=$(timeout "$delai" "$outil" --bootstrap-server "$courtiers" --describe --group "$groupe" 2>&1)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        if echo "$sortie" | grep -qiE 'error|exception|does not exist'; then
            echo "CRITICAL - ${libelle} : $(echo "$sortie" | grep -iE 'error|exception' | head -1 | cut -c1-140)"
            exit $CRITICAL
        fi

        # Colonne LAG : le retard de chaque partition, « - » quand aucun consommateur
        resultat=$(echo "$sortie" | awk '
            # Un titre par groupe, après une ligne vide
            $1 == "GROUP" { for (i = 1; i <= NF; i++) if ($i == "LAG") colonne = i; next }
            colonne && NF >= colonne {
                valeur = $colonne
                if (valeur ~ /^[0-9]+$/) { total += valeur; partitions++
                    if (valeur > pire) { pire = valeur; sujet = $2 "/" $3 } }
                else inactives++
            }
            END { printf "%d|%d|%d|%d|%s", total+0, pire+0, partitions+0, inactives+0, sujet }')
        IFS='|' read -r total pire partitions inactives sujet <<< "$resultat"

        [[ "${partitions:-0}" -eq 0 ]] && { echo "CRITICAL - ${libelle} : groupe ${groupe} sans consommateur actif"; exit $CRITICAL; }
        perfdata="'retard_total'=${total};${seuil_warning};${seuil_critical};0 'retard_max'=${pire};;;0 'partitions'=${partitions};;;0"

        if [[ "$total" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : groupe ${groupe} accuse ${total} message(s) de retard (pire ${sujet} à ${pire}) | ${perfdata}"; exit $CRITICAL
        elif [[ "$total" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : groupe ${groupe} accuse ${total} message(s) de retard (pire ${sujet} à ${pire}) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : groupe ${groupe} à ${total} message(s) de retard sur ${partitions} partition(s) | ${perfdata}"
        exit $OK
        ;;

    partitions)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        outil=$(trouver_outil kafka-topics)
        [[ -z "$outil" ]] && { echo "UNKNOWN - kafka-topics introuvable (préciser -d)"; exit $UNKNOWN; }

        sortie=$(timeout "$delai" "$outil" --bootstrap-server "$courtiers" --describe --under-replicated-partitions 2>&1)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        if echo "$sortie" | grep -qiE 'error|exception'; then
            echo "CRITICAL - ${libelle} : $(echo "$sortie" | grep -iE 'error|exception' | head -1 | cut -c1-140)"
            exit $CRITICAL
        fi
        [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | grep -m1 . | cut -c1-120))"; exit $CRITICAL; }
        sous_repliquees=$(echo "$sortie" | grep -c 'Topic:')
        [[ -z "$sortie" ]] && sous_repliquees=0

        sans_leader=$(timeout "$delai" "$outil" --bootstrap-server "$courtiers" --describe --unavailable-partitions 2>/dev/null | grep -c 'Topic:')
        perfdata="'partitions_sous_repliquees'=${sous_repliquees};${seuil_warning};${seuil_critical};0 'partitions_sans_leader'=${sans_leader:-0};;;0"

        # Une partition sans leader est indisponible en lecture comme en écriture
        if [[ "${sans_leader:-0}" -gt 0 ]]; then
            echo "CRITICAL - ${libelle} : ${sans_leader} partition(s) sans leader | ${perfdata}"; exit $CRITICAL
        fi
        if [[ "$sous_repliquees" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${sous_repliquees} partition(s) sous-répliquée(s) | ${perfdata}"; exit $CRITICAL
        elif [[ "$sous_repliquees" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${sous_repliquees} partition(s) sous-répliquée(s) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : toutes les partitions sont répliquées et disposent d'un leader | ${perfdata}"
        exit $OK
        ;;

    courtiers|topics)
        outil=$(trouver_outil kafka-broker-api-versions)
        [[ "$mode" == "topics" ]] && outil=$(trouver_outil kafka-topics)
        [[ -z "$outil" ]] && { echo "UNKNOWN - outils Kafka introuvables (préciser -d)"; exit $UNKNOWN; }

        if [[ "$mode" == "courtiers" ]]; then
            sortie=$(timeout "$delai" "$outil" --bootstrap-server "$courtiers" 2>&1)
            [[ $? -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
            nombre=$(echo "$sortie" | grep -c '^[a-zA-Z0-9._-]*:[0-9]* (id:')
            [[ "${nombre:-0}" -eq 0 ]] && { echo "CRITICAL - ${libelle} : aucun courtier joignable sur ${courtiers}"; exit $CRITICAL; }
            perfdata="'courtiers'=${nombre};;;0"
            if [[ -n "$seuil_critical" ]] && [[ "$nombre" -lt "$seuil_critical" ]]; then
                echo "CRITICAL - ${libelle} : ${nombre} courtier(s) joignable(s) | ${perfdata}"; exit $CRITICAL
            fi
            echo "OK - ${libelle} : ${nombre} courtier(s) joignable(s) | ${perfdata}"
            exit $OK
        fi

        sortie=$(timeout "$delai" "$outil" --bootstrap-server "$courtiers" --list 2>&1)
        [[ $? -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        if echo "$sortie" | grep -qiE 'error|exception'; then
            echo "CRITICAL - ${libelle} : cluster injoignable"
            exit $CRITICAL
        fi
        nombre=$(echo "$sortie" | grep -vc '^__' )
        echo "OK - ${libelle} : ${nombre} topic(s) publié(s) | 'topics'=${nombre};;;0"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (retard, partitions, courtiers, topics)"
        exit $UNKNOWN
        ;;
esac
