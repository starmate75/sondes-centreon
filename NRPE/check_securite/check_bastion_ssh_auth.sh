#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bastion_ssh_auth.sh
# Description : Détecte les attaques par force brute et le balayage de ports sur
#               le bastion SSH conteneurisé du NAS, en classant le journal sshd
#               sur une fenêtre glissante : échecs d'authentification,
#               abandons pré-authentification (scan) et connexions acceptées.
# Version     : 1.2
# Modif       : 1.2 : nom du programme lu sans processus
# Usage       : ./check_bastion_ssh_auth.sh -H <hote> [-w <warn>] [-c <crit>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Le bastion est le seul service du LAN joignable depuis Internet : c'est la
#   porte que l'on tape en premier. Trois signaux distincts sont suivis :
#     - les échecs d'authentification, qui signent une tentative de force brute
#       ou l'usage d'une clé révoquée ;
#     - les abandons pré-authentification, qui signent un balayage automatisé
#       (le robot ouvre le TCP, lit la bannière et raccroche) ;
#     - les connexions acceptées, dont un volume inhabituel trahit une clé
#       compromise (seuil séparé, voir -a).
#
#   Le journal est lu via le collecteur verrouillé du NAS (mot-clé
#   « bastion-journal ») : la sonde ne peut rien exécuter d'autre. La source est
#   le journal persistant écrit par s6-log dans le bind mount du conteneur —
#   « docker logs » ne conviendrait pas, il est détruit à chaque recréation
#   nocturne du conteneur par le cron de mise à jour des images.
#
#   L'adresse source n'est exploitable que parce que le conteneur tourne en
#   « network_mode: host ». En mode bridge, le proxy userland de Docker la
#   remplacerait par celle de la passerelle (192.0.2.1) : le comptage resterait
#   juste mais l'origine serait perdue. La sonde détecte ce cas et le signale
#   explicitement, pour éviter de conclure à tort que l'attaque vient du LAN.
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"

hote=""
utilisateur="supervision"
port_ssh=22
fenetre=60
seuil_warning=5
seuil_critical=15
scan_warning=50
scan_critical=200
acceptees_max=20
timeout_ssh=15

usage() {
    echo "Usage: ${PROGNAME} -H <hote> [-u <user>] [-S <port>] [-m <minutes>]"
    echo "       [-w <warn>] [-c <crit>] [-W <scan_warn>] [-C <scan_crit>]"
    echo "       [-a <acceptees_max>] [-t <timeout>] [-h]"
    echo ""
    echo "  -H  NAS hébergeant le bastion (obligatoire)"
    echo "  -u  Utilisateur SSH du collecteur (défaut: ${utilisateur})"
    echo "  -S  Port SSH du NAS (défaut: ${port_ssh})"
    echo "  -m  Fenêtre d'analyse en minutes (défaut: ${fenetre}, max 7 jours)"
    echo "  -w  WARNING sur les échecs d'authentification (défaut: ${seuil_warning})"
    echo "  -c  CRITICAL sur les échecs d'authentification (défaut: ${seuil_critical})"
    echo "  -W  WARNING sur les abandons pré-auth / scan (défaut: ${scan_warning})"
    echo "  -C  CRITICAL sur les abandons pré-auth / scan (défaut: ${scan_critical})"
    echo "  -a  Connexions acceptées au-delà desquelles alerter (défaut: ${acceptees_max})"
    echo "  -t  Timeout SSH en secondes (défaut: ${timeout_ssh})"
    exit $UNKNOWN
}

while getopts "H:u:S:m:w:c:W:C:a:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        S) port_ssh="$OPTARG" ;;
        m) fenetre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        W) scan_warning="$OPTARG" ;;
        C) scan_critical="$OPTARG" ;;
        a) acceptees_max="$OPTARG" ;;
        t) timeout_ssh="$OPTARG" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "${hote}" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }

journal=$(timeout 45 ssh -o ConnectTimeout="${timeout_ssh}" -o BatchMode=yes -o StrictHostKeyChecking=no \
    -p "${port_ssh}" "${utilisateur}@${hote}" bastion-journal 2>/dev/null)
code_ssh=$?

if [[ ${code_ssh} -ne 0 ]]; then
    echo "UNKNOWN - Collecteur SSH indisponible sur ${hote} (code ${code_ssh})"
    exit $UNKNOWN
fi

if [[ -z "${journal}" ]]; then
    echo "UNKNOWN - Journal du bastion illisible : conteneur arrêté ou LOG_STDOUT repassé à true"
    exit $UNKNOWN
fi

# s6-log horodate en ISO 8601 sur l'heure LOCALE du NAS (« AAAA-MM-JJ hh:mm:ss.ns ») :
# la comparaison lexicographique suffit pour découper la fenêtre, sans appeler
# date() sur chaque ligne. Le poller doit donc être dans le même fuseau que le NAS.
coupure=$(date -d "@$(( $(date +%s) - fenetre * 60 ))" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
[[ -z "${coupure}" ]] && { echo "UNKNOWN - Calcul de la fenêtre impossible"; exit $UNKNOWN; }

lecture=$(printf '%s\n' "${journal}" | awk -v coupure="${coupure}" '
    ($1 " " $2) < coupure { next }
    {
        ligne = $0
        # Adresse source : premier motif IPv4 rencontre
        ip = "-"
        if (match(ligne, /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/)) {
            ip = substr(ligne, RSTART, RLENGTH)
        }

        if (ligne ~ /Accepted (publickey|password|keyboard-interactive)/) {
            acceptees++
            next
        }
        if (ligne ~ /Failed (publickey|password|none)|Invalid user|Too many authentication failures|maximum authentication attempts|Authentication refused|not allowed because/) {
            echecs++
            if (ip != "-") src[ip]++
            next
        }
        if (ligne ~ /\[preauth\]|banner exchange|Unable to negotiate|Bad protocol version|kex_exchange_identification/) {
            preauth++
            if (ip != "-") src[ip]++
            next
        }
    }
    END {
        top = "-"; maxv = 0
        for (i in src) { if (src[i] > maxv) { maxv = src[i]; top = i } }
        printf "%d|%d|%d|%d|%s|%d", echecs+0, preauth+0, acceptees+0, length(src), top, maxv+0
    }')

IFS='|' read -r nb_echecs nb_preauth nb_acceptees nb_ip ip_top ip_top_nb <<< "${lecture}"

# Le proxy userland de Docker masque l'origine : le signaler plutot que de
# laisser croire que l'attaquant est sur le reseau du bridge.
note_ip=""
if [[ "${nb_ip}" -le 1 && "${ip_top}" =~ ^172\. ]]; then
    note_ip=" (origine masquée par le proxy Docker)"
elif [[ "${nb_ip}" -gt 0 && "${ip_top}" != "-" ]]; then
    note_ip=" — ${nb_ip} source(s), la plus active : ${ip_top} (${ip_top_nb})"
fi

perfdata="'echecs_auth'=${nb_echecs};${seuil_warning};${seuil_critical};0; "
perfdata+="'abandons_preauth'=${nb_preauth};${scan_warning};${scan_critical};0; "
perfdata+="'connexions_acceptees'=${nb_acceptees};;${acceptees_max};0; "
perfdata+="'sources_distinctes'=${nb_ip};;;0;"

resume="${nb_echecs} échec(s) d'auth, ${nb_preauth} abandon(s) pré-auth, ${nb_acceptees} connexion(s) acceptée(s) sur ${fenetre} min"

if [[ "${nb_echecs}" -ge "${seuil_critical}" ]]; then
    echo "CRITICAL - Force brute probable sur le bastion : ${resume}${note_ip} | ${perfdata}"
    exit $CRITICAL
fi

if [[ "${nb_preauth}" -ge "${scan_critical}" ]]; then
    echo "CRITICAL - Balayage massif du bastion : ${resume}${note_ip} | ${perfdata}"
    exit $CRITICAL
fi

if [[ "${nb_acceptees}" -gt "${acceptees_max}" ]]; then
    echo "CRITICAL - ${nb_acceptees} connexions acceptées (max attendu ${acceptees_max}) : clé possiblement compromise — ${resume} | ${perfdata}"
    exit $CRITICAL
fi

if [[ "${nb_echecs}" -ge "${seuil_warning}" ]]; then
    echo "WARNING - Échecs d'authentification répétés sur le bastion : ${resume}${note_ip} | ${perfdata}"
    exit $WARNING
fi

if [[ "${nb_preauth}" -ge "${scan_warning}" ]]; then
    echo "WARNING - Balayage du bastion en cours : ${resume}${note_ip} | ${perfdata}"
    exit $WARNING
fi

echo "OK - ${resume} | ${perfdata}"
exit $OK
