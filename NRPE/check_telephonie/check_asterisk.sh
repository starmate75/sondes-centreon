#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_asterisk.sh
# Description : Supervise un IPBX Asterisk depuis la machine : trunks SIP
#               enregistrés, appels en cours, canaux actifs et files d'attente
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_asterisk.sh [-m <trunks|appels|canaux|files>]
#               [-n <nb_attendu>] [-f <regex>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="trunks"
nb_attendu=""
filtre=""
seuil_warning=""
seuil_critical=""
libelle="Asterisk"
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        trunks trunks SIP enregistrés auprès de l'opérateur (défaut)
        appels appels en cours
        canaux canaux actifs, tous types confondus
        files  appelants en attente dans les files
  -n  Nombre de trunks attendu (mode trunks)
  -f  Ne considérer que les objets dont le nom correspond à cette regex
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 20)

À exécuter sur l'IPBX. L'utilisateur doit appartenir au groupe asterisk.
AIDE
}

while getopts "m:n:f:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) nb_attendu="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v asterisk >/dev/null 2>&1 || { echo "UNKNOWN - asterisk introuvable"; exit $UNKNOWN; }

executer() {
    timeout "$delai" asterisk -rx "$1" 2>&1
}

# Un client CLI qui ne joint pas le démon renvoie un message explicite
test_connexion=$(executer "core show version")
if echo "$test_connexion" | grep -qiE 'unable to connect|no such file|permission denied'; then
    echo "CRITICAL - ${libelle} : démon injoignable ($(echo "$test_connexion" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

case "$mode" in
    trunks)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        # PJSIP a remplacé chan_sip : on essaie les deux pilotes
        sortie=$(executer "pjsip show registrations")
        if echo "$sortie" | grep -qiE 'no such command|command not found'; then
            sortie=$(executer "sip show registry")
            lignes=$(echo "$sortie" | grep -E '^[0-9a-zA-Z._-]+:[0-9]+')
        else
            lignes=$(echo "$sortie" | grep -E '^ *[a-zA-Z0-9._-]+/sips?:')
        fi
        [[ -n "$filtre" ]] && lignes=$(echo "$lignes" | grep -E "$filtre")
        total=$(echo "$lignes" | grep -c .)
        enregistres=$(echo "$lignes" | grep -cw 'Registered')

        non_enregistres=$(( ${total:-0} - ${enregistres:-0} ))
        [[ "$non_enregistres" -lt 0 ]] && non_enregistres=0
        perfdata="'trunks_non_enregistres'=${non_enregistres};${seuil_warning};${seuil_critical};0 'trunks'=${total:-0};;;0"

        if [[ "${total:-0}" -eq 0 ]]; then
            echo "UNKNOWN - ${libelle} : aucun trunk déclaré | ${perfdata}"
            exit $UNKNOWN
        fi
        if [[ -n "$nb_attendu" ]] && [[ "${enregistres:-0}" -lt "$nb_attendu" ]]; then
            echo "CRITICAL - ${libelle} : ${enregistres}/${nb_attendu} trunk(s) enregistré(s) | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ "$non_enregistres" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${non_enregistres}/${total} trunk(s) non enregistré(s) | ${perfdata}"; exit $CRITICAL
        elif [[ "$non_enregistres" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${non_enregistres}/${total} trunk(s) non enregistré(s) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${enregistres}/${total} trunk(s) enregistré(s) | ${perfdata}"
        exit $OK
        ;;

    appels|canaux)
        [[ -z "$seuil_warning"  ]] && seuil_warning=50
        [[ -z "$seuil_critical" ]] && seuil_critical=100
        sortie=$(executer "core show channels")
        appels=$(echo "$sortie" | grep -oE '[0-9]+ active call' | grep -oE '^[0-9]+')
        canaux=$(echo "$sortie" | grep -oE '[0-9]+ active channel' | grep -oE '^[0-9]+')
        [[ -z "$appels" || -z "$canaux" ]] && { echo "UNKNOWN - ${libelle} : compteurs d'appels illisibles"; exit $UNKNOWN; }

        if [[ "$mode" == "appels" ]]; then valeur="$appels"; sujet="appel(s) en cours"
        else valeur="$canaux"; sujet="canal/canaux actif(s)"; fi
        perfdata="'appels'=${appels};${seuil_warning};${seuil_critical};0 'canaux'=${canaux};;;0"

        if [[ "$valeur" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${valeur} ${sujet} | ${perfdata}"; exit $CRITICAL
        elif [[ "$valeur" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${valeur} ${sujet} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${valeur} ${sujet} | ${perfdata}"
        exit $OK
        ;;

    files)
        [[ -z "$seuil_warning"  ]] && seuil_warning=5
        [[ -z "$seuil_critical" ]] && seuil_critical=15
        sortie=$(executer "queue show")
        if echo "$sortie" | grep -qiE 'no such command'; then
            echo "UNKNOWN - ${libelle} : module de files d'attente non chargé"
            exit $UNKNOWN
        fi
        # Une ligne d'en-tête par file : « support has 3 calls (max unlimited) in ... »
        entetes=$(echo "$sortie" | grep -E '^[^ ]+ +has [0-9]+ calls')
        [[ -n "$filtre" ]] && entetes=$(echo "$entetes" | grep -E "$filtre")
        # « N callers » indique les appelants en attente dans chaque file
        en_attente=$(echo "$entetes" | grep -oE '[0-9]+ calls' | grep -oE '^[0-9]+' | awk '{ somme += $1 } END { print somme+0 }')
        files=$(echo "$entetes" | grep -c .)
        [[ "$files" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucune file d'attente ne correspond"; exit $UNKNOWN; }
        perfdata="'appelants_en_attente'=${en_attente:-0};${seuil_warning};${seuil_critical};0 'files'=${files:-0};;;0"

        if [[ "${en_attente:-0}" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${en_attente} appelant(s) en attente sur ${files} file(s) | ${perfdata}"; exit $CRITICAL
        elif [[ "${en_attente:-0}" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${en_attente} appelant(s) en attente sur ${files} file(s) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${en_attente:-0} appelant(s) en attente sur ${files:-0} file(s) | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (trunks, appels, canaux, files)"
        exit $UNKNOWN
        ;;
esac
