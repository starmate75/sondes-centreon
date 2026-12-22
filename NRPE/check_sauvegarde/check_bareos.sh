#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bareos.sh
# Description : Supervise un directeur Bareos ou Bacula via bconsole : jobs en
#               erreur sur une période, âge du dernier job réussi et volumes
#               en erreur ou saturés
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bareos.sh -m <echecs|dernier|volumes|directeur>
#               [-j <nom_job>] [-H <heures>] [-w <warn>] [-c <crit>]
#               [-b <bconsole>] [-C <fichier_conf>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode=""
nom_job=""
heures=24
seuil_warning=""
seuil_critical=""
bconsole="bconsole"
fichier_conf=""
libelle=""
delai=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode (obligatoire) :
        echecs    nombre de jobs terminés en erreur sur la période
        dernier   âge en heures du dernier job réussi (-j recommandé)
        volumes   volumes en état Error ou Full sans espace recyclable
        directeur disponibilité du directeur
  -j  Restreindre à ce nom de job
  -H  Période analysée en heures (défaut 24)
  -w  Seuil warning
  -c  Seuil critical
  -b  Chemin de bconsole (défaut bconsole dans le PATH)
  -C  Fichier de configuration bconsole
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 50)
AIDE
}

while getopts "m:j:H:w:c:b:C:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        j) nom_job="$OPTARG" ;;
        H) heures="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        b) bconsole="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$mode" ]] && { echo "UNKNOWN - Mode manquant (-m)"; exit $UNKNOWN; }
command -v "$bconsole" >/dev/null 2>&1 || { echo "UNKNOWN - ${bconsole} introuvable"; exit $UNKNOWN; }

arguments_console=()
[[ -n "$fichier_conf" ]] && arguments_console=(-c "$fichier_conf")

# Envoie une commande au directeur et retourne sa sortie brute
console() {
    echo "$1" | timeout "$delai" "$bconsole" "${arguments_console[@]}" 2>&1
}

# Compare une valeur à un seuil, seuil vide = jamais atteint
depasse() {
    local v="$1" s="$2"
    [[ -z "$s" ]] && return 1
    [[ "$v" -ge "$s" ]]
}

if [[ "$mode" == "directeur" ]]; then
    [[ -z "$libelle" ]] && libelle="Directeur Bareos"
    sortie=$(console "version")
    if [[ $? -ne 0 ]] || ! echo "$sortie" | grep -qiE 'version|bareos|bacula'; then
        echo "CRITICAL - ${libelle} : directeur injoignable"
        exit $CRITICAL
    fi
    version=$(echo "$sortie" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    echo "OK - ${libelle} : joignable (version ${version:-inconnue}) | 'disponible'=1;;;0;1"
    exit $OK
fi

if [[ "$mode" == "volumes" ]]; then
    [[ -z "$libelle" ]] && libelle="Volumes Bareos"
    sortie=$(console "list media")
    [[ $? -ne 0 ]] && { echo "CRITICAL - ${libelle} : directeur injoignable"; exit $CRITICAL; }

    # La sortie est un tableau ASCII : les lignes de données commencent par « | <nombre> »
    if ! echo "$sortie" | grep -qE '^\| *[0-9,]+ *\|'; then
        echo "UNKNOWN - ${libelle} : aucun volume listé par le directeur"
        exit $UNKNOWN
    fi
    en_erreur=$(echo "$sortie" | grep -cE '^\| *[0-9,]+ *\|.*\| *Error *\|')
    pleins=$(echo "$sortie"    | grep -cE '^\| *[0-9,]+ *\|.*\| *Full *\|')
    total=$(echo "$sortie"     | grep -cE '^\| *[0-9,]+ *\|')

    [[ -z "$seuil_warning"  ]] && seuil_warning=1
    [[ -z "$seuil_critical" ]] && seuil_critical=1
    perfdata="'volumes_erreur'=${en_erreur};${seuil_warning};${seuil_critical};0 'volumes_pleins'=${pleins};;;0 'volumes_total'=${total};;;0"

    if depasse "$en_erreur" "$seuil_critical"; then
        echo "CRITICAL - ${libelle} : ${en_erreur} volume(s) en erreur sur ${total} | ${perfdata}"; exit $CRITICAL
    elif depasse "$en_erreur" "$seuil_warning"; then
        echo "WARNING - ${libelle} : ${en_erreur} volume(s) en erreur sur ${total} | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : ${total} volume(s), aucun en erreur, ${pleins} plein(s) | ${perfdata}"
    exit $OK
fi

# Les modes restants exploitent l'historique des jobs
commande="list jobs hours=${heures}"
[[ -n "$nom_job" ]] && commande="list jobs job=${nom_job} hours=${heures}"
sortie=$(console "$commande")
[[ $? -ne 0 ]] && { echo "CRITICAL - Bareos : directeur injoignable"; exit $CRITICAL; }

# Colonnes : jobid | name | starttime | type | level | jobfiles | jobbytes | jobstatus
lignes=$(echo "$sortie" | grep -E '^\| *[0-9,]+ *\|')

case "$mode" in
    echecs)
        [[ -z "$libelle" ]] && libelle="Jobs Bareos"
        total=$(echo "$lignes" | grep -c .)
        # Statuts terminaux en erreur : E (erreur), f (fatal), A (annulé)
        [[ "$total" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun job exécuté sur ${heures}h"; exit $UNKNOWN; }
        echecs=$(echo "$lignes" | awk -F'|' 'NF > 2 { gsub(/ /,"",$(NF-1)); if ($(NF-1) ~ /^[EfA]$/) n++ } END { print n+0 }')
        noms=$(echo "$lignes" | awk -F'|' 'NF > 2 { statut=$(NF-1); gsub(/ /,"",statut); if (statut ~ /^[EfA]$/) { gsub(/^ +| +$/,"",$3); print $3 } }' | sort -u | paste -sd' ' -)

        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        perfdata="'jobs_echec'=${echecs};${seuil_warning};${seuil_critical};0 'jobs_total'=${total};;;0"

        if depasse "$echecs" "$seuil_critical"; then
            echo "CRITICAL - ${libelle} : ${echecs} échec(s) sur ${heures}h (${noms}) | ${perfdata}"; exit $CRITICAL
        elif depasse "$echecs" "$seuil_warning"; then
            echo "WARNING - ${libelle} : ${echecs} échec(s) sur ${heures}h (${noms}) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} job(s) sur ${heures}h, ${echecs} en erreur | ${perfdata}"
        exit $OK
        ;;

    dernier)
        [[ -z "$libelle" ]] && libelle="Dernier job Bareos"
        # Statut T = terminé correctement
        derniere_date=$(echo "$lignes" | awk -F'|' 'NF > 2 { statut=$(NF-1); gsub(/ /,"",statut); if (statut != "T") next; for (i = 2; i < NF; i++) if (match($i, /[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}/)) { print substr($i, RSTART, RLENGTH); break } }' | sort | tail -1)
        if [[ -z "$derniere_date" ]]; then
            echo "CRITICAL - ${libelle} : aucun job réussi sur les ${heures} dernières heures"
            exit $CRITICAL
        fi
        horodatage=$(date -d "$derniere_date" +%s 2>/dev/null)
        [[ -z "$horodatage" ]] && { echo "UNKNOWN - ${libelle} : date illisible (${derniere_date})"; exit $UNKNOWN; }
        age=$(( ($(date +%s) - horodatage) / 3600 ))

        perfdata="'age_heures'=${age};${seuil_warning};${seuil_critical};0"
        if depasse "$age" "$seuil_critical"; then
            echo "CRITICAL - ${libelle} : ${age}h | ${perfdata}"; exit $CRITICAL
        elif depasse "$age" "$seuil_warning"; then
            echo "WARNING - ${libelle} : ${age}h | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${age}h | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (echecs, dernier, volumes, directeur)"
        exit $UNKNOWN
        ;;
esac
