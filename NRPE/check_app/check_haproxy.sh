#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_haproxy.sh
# Description : Supervise HAProxy par sa socket d'administration ou sa page de
#               statistiques : serveurs hors service, files d'attente, taux
#               d'erreur et saturation des sessions
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_haproxy.sh -m <backends|sessions|files|erreurs>
#               [-S <socket>] [-u <url_stats>] [-U <utilisateur>] [-P <motdepasse>]
#               [-f <regex>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SOCKET_DEFAUT="/run/haproxy/admin.sock"

mode="backends"
socket=""
url_stats=""
utilisateur=""
motdepasse=""
filtre=""
seuil_warning=""
seuil_critical=""
libelle="HAProxy"
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        backends serveurs en état DOWN dans les backends (défaut)
        sessions taux d'occupation des sessions, en pourcentage
        files    requêtes en file d'attente
        erreurs  réponses 5xx rapportées au total
  -S  Socket d'administration (défaut ${SOCKET_DEFAUT})
  -u  URL de la page de statistiques, si la socket n'est pas accessible
  -U  Utilisateur de la page de statistiques
  -P  Mot de passe de la page de statistiques
  -f  Ne considérer que les backends dont le nom correspond à cette regex
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

while getopts "m:S:u:U:P:f:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        S) socket="$OPTARG" ;;
        u) url_stats="$OPTARG" ;;
        U) utilisateur="$OPTARG" ;;
        P) motdepasse="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$socket" && -z "$url_stats" ]] && socket="$SOCKET_DEFAUT"

# HAProxy expose les mêmes colonnes CSV par la socket et par la page web
if [[ -n "$url_stats" ]]; then
    arguments=(-s -S --max-time "$delai")
    [[ -n "$utilisateur" ]] && arguments+=(-u "${utilisateur}:${motdepasse}")
    separateur="&"
    [[ "$url_stats" != *"?"* ]] && separateur="?"
    csv=$(curl "${arguments[@]}" "${url_stats}${separateur}stats;csv" 2>/dev/null)
    [[ -z "$csv" ]] && { echo "CRITICAL - ${libelle} : page de statistiques injoignable sur ${url_stats}"; exit $CRITICAL; }
else
    [[ ! -S "$socket" ]] && { echo "UNKNOWN - ${libelle} : socket ${socket} introuvable (préciser -S ou -u)"; exit $UNKNOWN; }
    if command -v socat >/dev/null 2>&1; then
        csv=$(echo "show stat" | timeout "$delai" socat stdio "$socket" 2>/dev/null)
    elif command -v nc >/dev/null 2>&1; then
        csv=$(echo "show stat" | timeout "$delai" nc -U "$socket" 2>/dev/null)
    else
        echo "UNKNOWN - ${libelle} : socat ou nc requis pour interroger la socket"
        exit $UNKNOWN
    fi
    [[ -z "$csv" ]] && { echo "CRITICAL - ${libelle} : socket ${socket} muette (droits insuffisants ?)"; exit $CRITICAL; }
fi

# Colonnes utiles du CSV : 1 pxname, 2 svname, 5 scur, 6 smax, 7 slim,
# 3 qcur, 18 status, 36 hrsp_5xx, 8 stot
resultat=$(echo "$csv" | awk -F',' -v filtre="$filtre" '
    # Positions relevées sur la ligne des noms : elles varient selon la version
    /^#/ { sub(/^# */, ""); for (i = 1; i <= NF; i++) col[$i] = i; next }
    NF < 18 || !("hrsp_5xx" in col) { next }
    {
        proxy = $1; serveur = $2
        if (filtre != "" && proxy !~ filtre) next
        if (serveur == "FRONTEND") { sessions_courantes += $5; limite += $7; next }
        if (serveur == "BACKEND")  { file += $3; erreurs_5xx += $(col["hrsp_5xx"]); total_requetes += $(col["stot"]); proxies++; next }
        serveurs++
        if ($18 ~ /^(DOWN|MAINT|NOLB)/) { hors_service++; liste = liste proxy "/" serveur "(" $18 ") " }
    }
    END {
        printf "%d|%d|%d|%d|%d|%d|%d|%d|%s", proxies+0, serveurs+0, hors_service+0, sessions_courantes+0,
               limite+0, file+0, erreurs_5xx+0, total_requetes+0, liste
    }')

IFS='|' read -r proxies serveurs hors_service sessions limite file erreurs total_requetes liste <<< "$resultat"
[[ "${proxies:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : statistiques illisibles ou aucun backend ne correspond"; exit $UNKNOWN; }

case "$mode" in
    backends)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=2
        [[ "${serveurs:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun serveur trouvé dans les statistiques"; exit $UNKNOWN; }
        perfdata="'serveurs_hors_service'=${hors_service};${seuil_warning};${seuil_critical};0 'serveurs'=${serveurs};;;0"

        if [[ "$hors_service" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${hors_service}/${serveurs} serveur(s) hors service — $(echo "$liste" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        elif [[ "$hors_service" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${hors_service}/${serveurs} serveur(s) hors service — $(echo "$liste" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${serveurs} serveur(s), tous opérationnels | ${perfdata}"
        exit $OK
        ;;

    sessions)
        [[ -z "$seuil_warning"  ]] && seuil_warning=80
        [[ -z "$seuil_critical" ]] && seuil_critical=90
        [[ "${limite:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : limite de sessions non publiée"; exit $UNKNOWN; }
        taux=$(awk -v s="$sessions" -v l="$limite" 'BEGIN{ printf "%.1f", s*100/l }')
        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'sessions'=${sessions};;;0;${limite}"

        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${sessions}/${limite} sessions (${taux}%) | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${sessions}/${limite} sessions (${taux}%) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${sessions}/${limite} sessions (${taux}%) | ${perfdata}"
        exit $OK
        ;;

    files)
        [[ -z "$seuil_warning"  ]] && seuil_warning=10
        [[ -z "$seuil_critical" ]] && seuil_critical=100
        perfdata="'file_attente'=${file};${seuil_warning};${seuil_critical};0"
        # Une file qui se remplit signale des backends trop lents ou saturés
        if [[ "${file:-0}" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${file} requête(s) en file d'attente | ${perfdata}"; exit $CRITICAL
        elif [[ "${file:-0}" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${file} requête(s) en file d'attente | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${file} requête(s) en file d'attente | ${perfdata}"
        exit $OK
        ;;

    erreurs)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=5
        if [[ "${total_requetes:-0}" -eq 0 ]]; then
            echo "OK - ${libelle} : aucune requête traitée depuis le démarrage | 'taux_5xx'=0%;${seuil_warning};${seuil_critical};0;100"
            exit $OK
        fi
        taux=$(awk -v e="$erreurs" -v t="$total_requetes" 'BEGIN{ printf "%.2f", e*100/t }')
        perfdata="'taux_5xx'=${taux}%;${seuil_warning};${seuil_critical};0;100 'erreurs_5xx'=${erreurs};;;0 'requetes'=${total_requetes};;;0"

        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${taux}% de 5xx (${erreurs}/${total_requetes}) | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${taux}% de 5xx (${erreurs}/${total_requetes}) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${taux}% de 5xx (${erreurs}/${total_requetes}) | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (backends, sessions, files, erreurs)"
        exit $UNKNOWN
        ;;
esac
