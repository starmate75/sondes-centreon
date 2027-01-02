#!/usr/bin/env bash
# =============================================================================
# NOM         : check_androidtv_adb.sh
# DESCRIPTION : Surveille un boîtier Android TV (NVIDIA Shield) par ADB réseau :
#               Kodi (plantages, erreurs, lectures, mise à jour), plantages des
#               applications et du système, surchauffe, stockage, mémoire,
#               redémarrages, réseau, accès au NAS, HDMI, veille, versions et
#               applications désactivées restées désactivées
# USAGE       : check_androidtv_adb.sh -H <hote> -m <mode> [-P <port>]
#               [-w <warning>] [-c <critical>] [-f <heures>] [-k <paquet>]
#               [-x <regex_exclusion>] [-i <interface>] [-p <chemin>]
#               [-N <cible>] [-R <hote:port>] [-S <hote:port>] [-D <paquets>]
#               [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.10
# MODIF       : 1.10 : nom du programme lu sans processus, déclaration et affectation séparées
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Un boîtier Android TV n'offre ni SNMP ni agent : ADB est la seule voie qui
#   donne accès au système. Sur la Shield, Kodi plante régulièrement sans que
#   rien ne le signale hors de l'écran.
#
#   La source des plantages est l'historique persistant des arrêts de processus
#   d'Android (dumpsys activity exit-info), qui survit aux redémarrages et donne
#   la raison de chaque arrêt. Mais sur la Shield, Kodi ne se termine jamais
#   proprement : à chaque fermeture, le pilote GL NVIDIA (libnvglsi.so) fait un
#   SIGSEGV pendant le démontage, et Android enregistre un plantage natif. La
#   sonde ne compte donc comme plantage que ceux qui ne suivent pas la ligne
#   « Exiting the application » du journal Kodi ; quand le journal de la
#   session n'existe plus (Kodi n'en garde que deux), la signature du pilote
#   dans le tampon crash de logcat sert de repli. Ce tampon étant vidé au
#   redémarrage de l'appareil, un plantage antérieur aux deux sources est
#   compté « indéterminé », affiché mais sans alerte.
#
#   Chaque plantage est situé d'après le journal Kodi qui le précède : à la
#   reprise après une veille, pendant la lecture d'un fichier ou en navigation.
#   Un plantage dans la minute qui suit un réveil ou une mise en veille est
#   compté à part, sans alerte : Android relance Kodi et rien n'est perdu, mais
#   le décompte sur 30 jours (fichier d'état dans ETAT_DIR) montre s'il revient.
# =============================================================================
# PRÉREQUIS : sur l'appareil, Options pour les développeurs > Débogage USB et
#   Débogage réseau activés. La première connexion affiche une demande sur
#   l'écran (« Toujours autoriser depuis cet ordinateur ») : elle autorise la
#   clé ~/.android/adbkey de l'utilisateur qui lance adb, donc celle de
#   centreon-engine pour un check exécuté par le moteur :
#
#   sudo -u centreon-engine HOME=/var/lib/centreon-engine /usr/local/bin/adb connect <hote>:5555
# =============================================================================
# MODES :
#
#   kodi-plantages  plantages de Kodi en cours d'utilisation sur la fenêtre -f
#                   (défaut -w 1 -c 2) ; ceux du réveil ou de la mise en veille
#                   sont comptés à part, sans alerte
#   kodi-erreurs    lignes error/fatal du journal Kodi sur la fenêtre -f
#                   (défaut -w 50 -c 150, -x pour exclure un bruit connu)
#   kodi-lecture    fichiers que Kodi n'a pas pu ouvrir sur la fenêtre -f
#                   (défaut -w 1 -c 10)
#   kodi-maj        WARNING si une version stable plus récente de Kodi est
#                   disponible par la source qui l'a installé : Play Store
#                   (page de l'application) ou, sinon, mirrors.kodi.tv
#                   (curl depuis le poller)
#   kodi-cache      taille des données de Kodi (miniatures surtout, jamais
#                   purgées), en Go (défaut -w 4 -c 6)
#   kodi-addons     erreurs des extensions de Kodi sur la fenêtre -f, par
#                   extension, -x pour en exclure (défaut -w 5 -c 20)
#   kodi-bibliotheque films et épisodes de la bibliothèque ; avec -R et/ou -S
#                   (Radarr, Sonarr hote:port), fichiers importés sur la fenêtre
#                   -f avant le dernier lancement de Kodi mais absents de sa
#                   bibliothèque (défaut -w 1 -c 10, sqlite3 sur le poller)
#   kodi-en-lecture pendant une lecture : décodage matériel ou logiciel, HDR du
#                   film contre HDR de l'écran (API JSON-RPC de Kodi, active
#                   seulement Kodi à l'écran) ; WARNING si décodage logiciel ou
#                   film HDR sur écran sans HDR
#   applis-plantages plantages, blocages (ANR) et morts à l'écran des autres
#                   applications sur la fenêtre -f, Kodi exclu (il a son mode),
#                   -x pour exclure des paquets (défaut -w 2 -c 5)
#   systeme-alertes plantages des composants système (system_server, applis
#                   système, tombstones) relevés par Android sur la fenêtre -f
#                   (défaut -w 1 -c 3)
#   temperature     capteur le plus chaud, en °C (défaut -w 70 -c 80) ; CRITICAL
#                   dès qu'Android bride l'appareil pour surchauffe (statut ≥ 3),
#                   WARNING au premier palier
#   stockage        occupation du chemin -p, en % (défaut /data, -w 80 -c 90)
#   memoire         mémoire utilisée hors cache, en % (défaut -w 90 -c 95)
#   uptime          CRITICAL si le dernier démarrage suit un plantage du système
#                   (kernel panic, watchdog…) survenu il y a moins de -c heures
#                   (défaut 24, 0 = jamais), WARNING si redémarré depuis moins de
#                   -w minutes (défaut 10)
#   reseau          CRITICAL si l'interface -i n'est pas connectée (défaut eth0) ;
#                   nouvelles erreurs de réception/émission depuis le contrôle
#                   précédent (câble, port) : -w et -c, 0 = ignorées
#   acces-nas       l'appareil ouvre-t-il une connexion TCP vers -N hote:port
#                   (partage SMB du NAS : 445) ? CRITICAL sinon
#   hdmi            écran allumé ou non, mode vidéo actif, HDR annoncé par
#                   l'écran ; avec -w hdr, WARNING si l'écran allumé n'annonce
#                   aucun HDR
#   internet        résolution DNS et réponse de -N (défaut www.google.com)
#                   depuis l'appareil, CRITICAL sinon
#   telecommande    WARNING si aucune télécommande Bluetooth n'est connectée
#                   (pile vide le plus souvent : son niveau n'est pas exposé)
#   horloge         écart d'heure avec le poller, en secondes (défaut -w 5 -c 60)
#   charge          occupation processeur mesurée sur 2 s, en % (défaut -w 80 -c 95)
#   veille          état éveillé/veille et application au premier plan (OK)
#   version         Android, build, correctifs de sécurité, Kodi (OK)
#   applis-desactivees WARNING si un paquet de la liste -D (séparés par des
#                   virgules) est de nouveau activé : une mise à jour système
#                   NVIDIA peut réactiver ce qu'on a désactivé par pm disable-user
#                   (nettoyer_shield.sh) ; un paquet absent est ignoré
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   ./check_androidtv_adb.sh -H 192.0.2.220 -m kodi-plantages
#   ./check_androidtv_adb.sh -H 192.0.2.220 -m kodi-erreurs -x 'mirrors\.kodi\.tv'
#   ./check_androidtv_adb.sh -H 192.0.2.220 -m temperature -w 70 -c 80
#   ./check_androidtv_adb.sh -H 192.0.2.220 -m acces-nas -N 192.0.2.198:445
#   ./check_androidtv_adb.sh -H 192.0.2.220 -m hdmi -w hdr
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   $USER1$/check_androidtv_adb.sh -H $HOSTADDRESS$ -m $_SERVICEMODE$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')
readonly PROGNAME="${0##*/}"
# Les températures arrivent avec un point décimal, que printf refuse en locale française
export LC_NUMERIC=C

# Valeurs par défaut
HOST=""
PORT=5555
MODE=""
WARN=""
CRIT=""
FENETRE=24
PAQUET="org.xbmc.kodi"
EXCLUSION=""
INTERFACE="eth0"
CHEMIN="/data"
NAS=""
RADARR=""
SONARR=""
TIMEOUT=20
DESACTIVES=""
readonly ETAT_DIR="/var/lib/centreon/centplugins"
readonly MIROIR_KODI="https://mirrors.kodi.tv/releases/android"
readonly PLAY_STORE="https://play.google.com/store/apps/details"
readonly CREDENTIALS_ARR="/etc/centreon/supervision_arr.conf"

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

usage() {
    echo "Usage: ${PROGNAME} -H <hote> -m <mode> [-P <port>] [-w <warning>] [-c <critical>]"
    echo "       [-f <heures>] [-k <paquet>] [-x <regex>] [-i <interface>] [-p <chemin>]"
    echo "       [-N <hote:port>] [-D <paquets>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -H  Adresse de l'appareil Android TV (obligatoire)"
    echo "  -m  Mode : kodi-plantages, kodi-erreurs, kodi-lecture, kodi-maj, kodi-cache,"
    echo "      kodi-addons, kodi-bibliotheque, kodi-en-lecture, applis-plantages,"
    echo "      systeme-alertes, temperature, stockage, memoire, uptime, reseau, acces-nas,"
    echo "      internet, hdmi, telecommande, horloge, charge, veille, version,"
    echo "      applis-desactivees (obligatoire)"
    echo "  -P  Port ADB (défaut: ${PORT})"
    echo "  -w  Seuil WARNING (défaut selon le mode)"
    echo "  -c  Seuil CRITICAL (défaut selon le mode)"
    echo "  -f  Fenêtre d'analyse en heures des modes à historique (défaut: ${FENETRE})"
    echo "  -k  Paquet Kodi (défaut: ${PAQUET})"
    echo "  -x  Expression régulière à ignorer : erreurs (kodi-erreurs), paquets"
    echo "      (applis-plantages) ou extensions (kodi-addons)"
    echo "  -i  Interface réseau (défaut: ${INTERFACE})"
    echo "  -p  Chemin à mesurer en mode stockage (défaut: ${CHEMIN})"
    echo "  -N  Cible : hote:port (acces-nas, ex. 192.0.2.198:445) ou nom (internet)"
    echo "  -R  Radarr hote:port à recouper (kodi-bibliotheque), clé RADARR_KEY de ${CREDENTIALS_ARR}"
    echo "  -S  Sonarr hote:port à recouper (kodi-bibliotheque), clé SONARR_KEY de ${CREDENTIALS_ARR}"
    echo "  -D  Paquets qui doivent rester désactivés, séparés par des virgules (applis-desactivees)"
    echo "  -t  Timeout de chaque commande ADB en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "H:P:m:w:c:f:k:x:i:p:N:R:S:D:t:h" opt; do
    case "${opt}" in
        H) HOST="${OPTARG}" ;;
        P) PORT="${OPTARG}" ;;
        m) MODE="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        f) FENETRE="${OPTARG}" ;;
        k) PAQUET="${OPTARG}" ;;
        x) EXCLUSION="${OPTARG}" ;;
        i) INTERFACE="${OPTARG}" ;;
        p) CHEMIN="${OPTARG}" ;;
        N) NAS="${OPTARG}" ;;
        R) RADARR="${OPTARG}" ;;
        S) SONARR="${OPTARG}" ;;
        D) DESACTIVES="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if ! command -v adb &>/dev/null; then
    echo "UNKNOWN - Commande 'adb' introuvable (paquet adb)"
    exit $UNKNOWN
fi

[[ -z "${HOST}" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }
[[ "${FENETRE}" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Fenêtre invalide (-f en heures)"; exit $UNKNOWN; }

case "${MODE}" in
    kodi-plantages) : "${WARN:=1}"  "${CRIT:=2}" ;;
    kodi-erreurs)   : "${WARN:=50}" "${CRIT:=150}" ;;
    temperature)    : "${WARN:=70}" "${CRIT:=80}" ;;
    stockage)       : "${WARN:=80}" "${CRIT:=90}" ;;
    memoire)        : "${WARN:=90}" "${CRIT:=95}" ;;
    uptime)         : "${WARN:=10}" "${CRIT:=24}" ;;
    kodi-lecture)   : "${WARN:=1}"  "${CRIT:=10}" ;;
    applis-plantages) : "${WARN:=2}" "${CRIT:=5}" ;;
    systeme-alertes)  : "${WARN:=1}" "${CRIT:=3}" ;;
    reseau)         : "${WARN:=1}"  "${CRIT:=50}" ;;
    acces-nas)      [[ "${NAS}" =~ ^[^:]+:[0-9]+$ ]] || { echo "UNKNOWN - Cible hote:port manquante (-N)"; exit $UNKNOWN; } ;;
    kodi-maj)       command -v curl &>/dev/null || { echo "UNKNOWN - Commande 'curl' introuvable"; exit $UNKNOWN; } ;;
    kodi-cache)     : "${WARN:=4}"  "${CRIT:=6}" ;;
    kodi-addons)    : "${WARN:=5}"  "${CRIT:=20}" ;;
    kodi-bibliotheque)
        : "${WARN:=1}" "${CRIT:=10}"
        command -v sqlite3 &>/dev/null || { echo "UNKNOWN - Commande 'sqlite3' introuvable (paquet sqlite3)"; exit $UNKNOWN; }
        if [[ -n "${RADARR}${SONARR}" ]]; then
            command -v jq &>/dev/null && command -v curl &>/dev/null \
                || { echo "UNKNOWN - Commandes 'curl' et 'jq' requises avec -R/-S"; exit $UNKNOWN; }
        fi ;;
    kodi-en-lecture) command -v jq &>/dev/null || { echo "UNKNOWN - Commande 'jq' introuvable"; exit $UNKNOWN; } ;;
    internet)       : "${NAS:=www.google.com}" ;;
    horloge)        : "${WARN:=5}"  "${CRIT:=60}" ;;
    charge)         : "${WARN:=80}" "${CRIT:=95}" ;;
    hdmi|telecommande|veille|version) : ;;
    applis-desactivees)
        [[ "${DESACTIVES}" =~ ^[A-Za-z0-9_.,]+$ ]] || { echo "UNKNOWN - Liste de paquets manquante ou invalide (-D)"; exit $UNKNOWN; } ;;
    *) echo "UNKNOWN - Mode invalide (-m), voir -h"; exit $UNKNOWN ;;
esac

readonly CIBLE="${HOST}:${PORT}"
readonly JOURNAUX_KODI="/sdcard/Android/data/${PAQUET}/files/.kodi/temp"

# La clé autorisée sur l'appareil est celle du HOME de l'utilisateur qui lance
# adb : un HOME absent ou hérité d'un autre compte présenterait une clé inconnue
if [[ -z "${HOME:-}" ]] || [[ ! -w "${HOME}" ]]; then
    HOME=$(getent passwd "$(id -un)" | cut -d: -f6)
    export HOME
fi

# Termine la sonde : code, texte, perfdata facultatives
sortir() {
    local code="$1" texte="$2" perfdata="${3:-}"
    if [[ -n "${perfdata}" ]]; then
        echo "$(echo "${texte}" | cut -c1-300) | ${perfdata}"
    else
        echo "$(echo "${texte}" | cut -c1-300)"
    fi
    exit "${code}"
}

# Exécute une commande dans le shell de l'appareil
executer() {
    timeout "${TIMEOUT}" adb -s "${CIBLE}" shell "$1" 2>/dev/null
}

# Établit la connexion ADB. Deux tentatives : plusieurs services lancés en même
# temps démarrent chacun le serveur adb, et le perdant de la course échoue.
connecter() {
    local etat="" sortie=""
    etat=$(timeout "${TIMEOUT}" adb -s "${CIBLE}" get-state 2>&1)
    [[ "${etat}" == "device" ]] && return 0

    # Test TCP préalable : adb connect vers un hôte muet attend son propre délai
    # à chaque tentative, et le cumul dépasserait le timeout du moteur
    sortie=$(LC_ALL=C timeout 5 bash -c ">/dev/tcp/${HOST}/${PORT}" 2>&1)
    case $? in
        0)   : ;;
        124) sortir $CRITICAL "CRITICAL - ${HOST} injoignable (port ADB ${PORT} sans réponse)" ;;
        *)   [[ "${sortie}" == *refused* ]] \
                 && sortir $UNKNOWN "UNKNOWN - Port ADB ${PORT} refusé par ${HOST} : débogage réseau désactivé ?"
             sortir $CRITICAL "CRITICAL - ${HOST} injoignable ($(echo "${sortie}" | tail -1 | cut -c1-100))" ;;
    esac

    for _ in 1 2; do
        etat=$(timeout "${TIMEOUT}" adb -s "${CIBLE}" get-state 2>&1)
        [[ "${etat}" == "device" ]] && return 0
        sortie=$(timeout "${TIMEOUT}" adb connect "${CIBLE}" 2>&1)
        sleep 1
    done
    etat=$(timeout "${TIMEOUT}" adb -s "${CIBLE}" get-state 2>&1)
    [[ "${etat}" == "device" ]] && return 0

    # Une connexion restée « unauthorized » (course au démarrage du serveur adb,
    # ancienne session encore ouverte côté appareil) n'est jamais réauthentifiée :
    # adb connect répond « already connected ». Seule une reconnexion complète
    # présente de nouveau la clé ; l'appareil l'accepte sans rien demander s'il
    # la connaît déjà (constaté).
    if [[ "${etat} ${sortie}" == *unauthorized* ]]; then
        timeout "${TIMEOUT}" adb disconnect "${CIBLE}" >/dev/null 2>&1 || true
        sortie=$(timeout "${TIMEOUT}" adb connect "${CIBLE}" 2>&1)
        sleep 2
        etat=$(timeout "${TIMEOUT}" adb -s "${CIBLE}" get-state 2>&1)
        [[ "${etat}" == "device" ]] && return 0
    fi

    case "${etat} ${sortie}" in
        *unauthorized*|*"failed to authenticate"*)
            sortir $UNKNOWN "UNKNOWN - ADB non autorisé sur ${HOST} pour la clé de $(id -un), même après reconnexion : accepter la demande sur l'écran de l'appareil (télé allumée) ; sans demande, couper puis réactiver le débogage réseau" ;;
        *"refused"*)
            sortir $UNKNOWN "UNKNOWN - Port ADB ${PORT} refusé par ${HOST} : débogage réseau désactivé ?" ;;
        *)
            sortir $CRITICAL "CRITICAL - ${HOST} injoignable en ADB ($(echo "${sortie}" | tr '\n' ' ' | cut -c1-120))" ;;
    esac
}

# Convertit une date locale « AAAA-MM-JJ HH:MM:SS[.mmm] » en secondes epoch
vers_epoch() {
    date -d "${1%%.*}" +%s 2>/dev/null
}

# Compare une valeur entière aux seuils (croissants) et termine la sonde
evaluer() {
    local valeur="$1" texte="$2" perfdata="$3"
    if [[ -n "${CRIT}" ]] && (( valeur >= CRIT )); then
        sortir $CRITICAL "CRITICAL - ${texte}" "${perfdata}"
    elif [[ -n "${WARN}" ]] && (( valeur >= WARN )); then
        sortir $WARNING "WARNING - ${texte}" "${perfdata}"
    fi
    sortir $OK "OK - ${texte}" "${perfdata}"
}

# Contexte d'un plantage d'après les repères du journal Kodi qui le précèdent
# (« epoch|repère|détail » triés) : catégorie<US>description
# Catégorie « veille » : réveil ou mise en veille dans la minute précédente.
# Kodi y est arrêté puis relancé par Android sans perte pour l'utilisateur,
# et ce cas se répète à chaque cycle de veille sur un boîtier qui en souffre.
contexte_plantage() {
    local t_crash="$1" reperes="$2"
    awk -F'|' -v t="${t_crash}" '
        $1 > t { exit }
        $2 == "reveil"   { reveil = $1 }
        $2 == "veille"   { veille = $1 }
        $2 == "ouverture"{ ouvert = $1; fichier = $3 }
        $2 == "fermeture"{ ferme = $1 }
        END {
            lecture = (ouvert != "" && ouvert > ferme) ? fichier : ""
            n = split(lecture, morceaux, "/"); nom = morceaux[n]; if (length(nom) > 28) nom = substr(nom, 1, 28) "…"
            proche_reveil = (reveil != "" && t - reveil <= 60)
            proche_veille = (veille != "" && t - veille <= 60)
            if (proche_reveil && proche_veille && veille >= reveil)
                texte = sprintf("réveil puis veille %d s après", veille - reveil)
            else if (proche_veille) texte = "à la mise en veille"
            else if (proche_reveil) texte = sprintf("%d s après le réveil", t - reveil)
            if (texte != "") {
                if (nom != "") texte = texte ", reprise de " nom
                printf "veille\037%s\n", texte
            } else if (nom != "") printf "lecture\037pendant la lecture de %s\n", nom
            else printf "navigation\037en navigation, aucune lecture\n"
        }' <<< "${reperes}"
}

mode_kodi_plantages() {
    local exits maintenant limite debut_journaux debut_crash signatures crash_buffer reperes
    local ts pid raison importance processus epoch t_crash code libelle categorie contexte
    local nb_util=0 nb_veille=0 nb_fermeture=0 nb_indetermine=0 nb_anr=0 dernier="" dernier_veille="" etat_kodi
    local t_dernier=0 t_dernier_veille=0
    local historique="" mois

    exits=$(executer "dumpsys activity exit-info ${PAQUET}")
    [[ -z "${exits}" ]] && sortir $UNKNOWN "UNKNOWN - Historique des arrêts illisible (dumpsys activity exit-info)"
    if ! executer "pm path ${PAQUET}" | grep -q "^package:"; then
        sortir $UNKNOWN "UNKNOWN - Paquet ${PAQUET} absent de ${HOST}"
    fi

    maintenant=$(date +%s)
    limite=$(( maintenant - FENETRE * 3600 ))
    mois=$(( maintenant - 30 * 86400 ))

    # Repères du journal Kodi : fermetures demandées, réveils, mises en veille,
    # ouvertures et fermetures de fichiers (epoch|repère|détail)
    reperes=$(executer "grep -hE 'Exiting the application|Got device (wakeup|sleep) intent|VideoPlayer::OpenFile: |CVideoPlayer::CloseFile' ${JOURNAUX_KODI}/kodi.old.log ${JOURNAUX_KODI}/kodi.log" \
        | while IFS= read -r ligne; do
            epoch=$(vers_epoch "${ligne:0:19}")
            [[ -z "${epoch}" ]] && continue
            case "${ligne}" in
                *"Exiting the application"*) echo "${epoch}|sortie|" ;;
                *"wakeup intent"*)           echo "${epoch}|reveil|" ;;
                *"sleep intent"*)            echo "${epoch}|veille|" ;;
                *"OpenFile: "*)              echo "${epoch}|ouverture|${ligne#*OpenFile: }" ;;
                *CloseFile*)                 echo "${epoch}|fermeture|" ;;
            esac
        done | sort -t'|' -k1,1n)
    debut_journaux=$(executer "head -1 ${JOURNAUX_KODI}/kodi.old.log 2>/dev/null || head -1 ${JOURNAUX_KODI}/kodi.log" \
        | LC_ALL=C sed 's/^\xEF\xBB\xBF//' | cut -c1-19)
    debut_journaux=$(vers_epoch "${debut_journaux}")
    [[ -z "${debut_journaux}" ]] && debut_journaux=${maintenant}

    # Signature du plantage de démontage du pilote GL NVIDIA (repli sans journal).
    # Le tampon crash est vidé au redémarrage de l'appareil, contrairement à exit-info.
    crash_buffer=$(executer "logcat -b crash -d -v epoch")
    signatures=$(echo "${crash_buffer}" | grep 'libnvglsi.so (NvCommon::NvMutex' | awk '{print int($1)}' | sort -u)
    debut_crash=$(echo "${crash_buffer}" | awk '$1 ~ /^[0-9]+\.[0-9]+$/ {print int($1); exit}')
    [[ -z "${debut_crash}" ]] && debut_crash=${maintenant}

    # Historique des plantages classés (epoch|catégorie), pour la récurrence sur
    # 30 jours : exit-info n'est lu que sur la fenêtre -f et le journal Kodi ne
    # couvre que deux sessions
    [[ -w "${ETAT_DIR}" ]] && historique="${ETAT_DIR}/check_androidtv_adb_${HOST}_plantages_kodi.hist"
    historiser() {
        [[ -n "${historique}" ]] || return 0
        grep -q "^$1|" "${historique}" 2>/dev/null || echo "$1|$2" >> "${historique}"
    }

    while IFS='|' read -r ts pid raison importance processus; do
        [[ -z "${ts}" ]] && continue
        [[ "${processus}" != "${PAQUET}" ]] && continue
        epoch=$(vers_epoch "${ts}")
        [[ -z "${epoch}" ]] && continue
        (( epoch < limite )) && continue
        code=${raison%% *}
        libelle=""

        case "${code}" in
            4) libelle="plantage Java" ;;
            6) libelle="ne répond plus (ANR)"; (( nb_anr++ )) ;;
            7) libelle="échec au démarrage" ;;
            2|3)
                # Tuer un Kodi en arrière-plan pour libérer de la mémoire est normal ;
                # l'importance 100 signifie qu'il était à l'écran (125, service au
                # premier plan, est une tâche de fond que le système arrête souvent)
                [[ "${importance}" =~ ^[0-9]+$ ]] && (( importance <= 100 )) && libelle="tué par le système à l'écran" ;;
            5)
                local fermeture=0 s
                for s in $(awk -F'|' '$2 == "sortie" {print $1}' <<< "${reperes}"); do
                    (( s <= epoch && epoch - s <= 30 )) && { fermeture=1; break; }
                done
                if (( fermeture == 0 && epoch < debut_journaux )); then
                    for s in ${signatures}; do
                        (( s <= epoch && epoch - s <= 10 )) && { fermeture=1; break; }
                    done
                fi
                if (( fermeture == 1 )); then
                    (( nb_fermeture++ ))
                elif (( epoch < debut_journaux && epoch < debut_crash - 10 )); then
                    # Ni journal Kodi ni tampon crash ne couvrent ce moment : rien ne
                    # permet de trancher, et la cause la plus fréquente reste la fermeture
                    (( nb_indetermine++ ))
                else
                    libelle="plantage natif"
                fi
                ;;
        esac

        [[ -z "${libelle}" ]] && continue
        # exit-info horodate la fin du processus, jusqu'à 20 s après le signal :
        # l'heure exacte vient du tampon crash, par le PID
        t_crash=$(awk -v p="${pid}" '/Fatal signal/ && $0 ~ "pid " p " " {print int($1); exit}' <<< "${crash_buffer}")
        [[ -z "${t_crash}" ]] && t_crash=${epoch}
        if (( t_crash < debut_journaux )); then
            categorie="utilisation"; contexte="contexte inconnu (journal Kodi effacé)"
        else
            IFS=$'\x1f' read -r categorie contexte <<< "$(contexte_plantage "${t_crash}" "${reperes}")"
        fi
        if [[ "${categorie}" == "veille" ]]; then
            (( nb_veille++ ))
            historiser "${t_crash}" veille
            if (( t_crash > t_dernier_veille )); then
                t_dernier_veille=${t_crash}
                dernier_veille="$(date -d "@${t_crash}" '+%d/%m %Hh%M'), ${contexte}"
            fi
        else
            (( nb_util++ ))
            historiser "${t_crash}" utilisation
            if (( t_crash > t_dernier )); then
                t_dernier=${t_crash}
                dernier="$(date -d "@${t_crash}" '+%d/%m %Hh%M'), ${libelle}, ${contexte}"
            fi
        fi
    done < <(echo "${exits}" | awk '
        function vider() { if (ts != "") print ts "|" pid "|" raison "|" imp "|" proc; ts = pid = raison = imp = proc = "" }
        /ApplicationExitInfo #/ { vider() }
        /^ *timestamp=/  { sub(/^ *timestamp=/, "");  ts = $0 }
        /^ *pid=/        { sub(/^ *pid=/, "");        pid = $0 }
        /^ *process=/    { sub(/^ *process=/, "");    proc = $0 }
        /^ *reason=/     { sub(/^ *reason=/, "");     raison = $0 }
        /^ *importance=/ { sub(/^ *importance=/, ""); imp = $0 }
        END { vider() }')

    # Récurrence sur 30 jours, par catégorie
    recurrence() {
        [[ -n "${historique}" && -f "${historique}" ]] || return 0
        awk -F'|' -v m="${mois}" -v c="$1" '$1 >= m && $2 ~ c {n++} END {if (n > 0) printf "%d en 30 j", n}' "${historique}"
    }
    if [[ -n "${historique}" && -f "${historique}" ]]; then
        awk -F'|' -v m="${mois}" '$1 >= m' "${historique}" > "${historique}.tmp" && mv "${historique}.tmp" "${historique}"
    fi

    if [[ -n "$(executer "pidof ${PAQUET}")" ]]; then
        etat_kodi="Kodi lancé"
    else
        etat_kodi="Kodi fermé"
    fi

    local perfdata="'plantages_utilisation'=${nb_util};${WARN};${CRIT};0 'plantages_veille'=${nb_veille};;;0 'plantages_fermeture'=${nb_fermeture};;;0 'plantages_indetermines'=${nb_indetermine};;;0 'anr'=${nb_anr};;;0"
    local texte complement="" rec
    if (( nb_veille > 0 )); then
        rec=$(recurrence veille)
        complement="${nb_veille} au réveil/veille, sans alerte (${dernier_veille}${rec:+ / ${rec}}) / "
    fi
    complement+="${nb_fermeture} à la fermeture"
    (( nb_indetermine > 0 )) && complement+=", ${nb_indetermine} indéterminé(s) faute de traces"
    if (( nb_util > 0 )); then
        rec=$(recurrence utilisation)
        texte="Kodi : ${nb_util} plantage(s) en utilisation sur ${FENETRE} h (dernier : ${dernier}${rec:+ / ${rec}}) / ${complement} / ${etat_kodi}"
    else
        texte="Kodi : aucun plantage en utilisation sur ${FENETRE} h / ${complement} / ${etat_kodi}"
    fi
    evaluer "${nb_util}" "${texte}" "${perfdata}"
}

mode_kodi_erreurs() {
    local seuil_date lignes nb nb_fatal principales

    if ! executer "ls ${JOURNAUX_KODI}/kodi.log" | grep -q "kodi.log"; then
        sortir $UNKNOWN "UNKNOWN - Journal Kodi introuvable (${JOURNAUX_KODI}/kodi.log)"
    fi

    # Les horodatages du journal sont locaux et au format AAAA-MM-JJ HH:MM:SS :
    # une comparaison de chaînes suffit à appliquer la fenêtre
    seuil_date=$(date -d "@$(( $(date +%s) - FENETRE * 3600 ))" '+%F %T')
    lignes=$(executer "grep -hE ' (error|fatal) <' ${JOURNAUX_KODI}/kodi.old.log ${JOURNAUX_KODI}/kodi.log" \
        | awk -v s="${seuil_date}" 'substr($0, 1, 19) >= s')
    if [[ -n "${EXCLUSION}" ]] && [[ -n "${lignes}" ]]; then
        lignes=$(echo "${lignes}" | grep -vE -- "${EXCLUSION}")
    fi

    if [[ -z "${lignes}" ]]; then
        nb=0
        nb_fatal=0
    else
        nb=$(echo "${lignes}" | wc -l)
        nb_fatal=$(echo "${lignes}" | grep -c ' fatal <')
    fi

    local perfdata="'erreurs'=${nb};${WARN};${CRIT};0 'fatales'=${nb_fatal};;;0"
    if (( nb == 0 )); then
        sortir $OK "OK - Kodi : aucune erreur sur ${FENETRE} h" "${perfdata}"
    fi

    # Les trois messages les plus fréquents, nombres masqués pour les regrouper
    principales=$(echo "${lignes}" \
        | sed -E 's/^[0-9-]+ [0-9:.]+ T:[0-9]+ +(error|fatal) <[^>]*>: //; s/[0-9]+/N/g' \
        | sort | uniq -c | sort -rn | head -3 \
        | awk '{n = $1; $1 = ""; sub(/^ /, ""); printf "%s%s (%d)", (NR > 1 ? " / " : ""), substr($0, 1, 70), n}')

    evaluer "${nb}" "Kodi : ${nb} erreur(s) dont ${nb_fatal} fatale(s) sur ${FENETRE} h : ${principales}" "${perfdata}"
}

mode_temperature() {
    local thermique capteurs max perfdata="" nom valeur statut

    thermique=$(executer "dumpsys thermalservice")
    capteurs=$(echo "${thermique}" \
        | sed -n '/Current temperatures from HAL/,/Current cooling devices/p' \
        | grep -oE 'mValue=[0-9.-]+, mType=[0-9]+, mName=[^,]+' \
        | sed -E 's/mValue=([0-9.-]+), mType=[0-9]+, mName=(.*)/\1 \2/')
    [[ -z "${capteurs}" ]] && sortir $UNKNOWN "UNKNOWN - Aucune température lue (dumpsys thermalservice)"

    while read -r valeur nom; do
        perfdata+="'${nom}'=$(printf '%.1f' "${valeur}");${WARN};${CRIT};0 "
    done <<< "${capteurs}"

    read -r max nom < <(echo "${capteurs}" | sort -rn | head -1)
    max=$(printf '%.0f' "${max}")

    # Statut thermique d'Android : 0 aucun bridage, 1 léger, 2 modéré, 3 sévère,
    # 4 critique, 5 urgence, 6 arrêt. Le bridage précède l'arrêt thermique et
    # se déclenche sur des capteurs que le HAL n'expose pas toujours.
    statut=$(echo "${thermique}" | grep -m1 -oE 'Thermal Status: [0-9]+' | grep -oE '[0-9]+$')
    [[ "${statut}" =~ ^[0-9]+$ ]] || statut=0
    perfdata+="'bridage'=${statut};1;3;0;6"
    local libelles=(aucun léger modéré sévère critique urgence arrêt)
    if (( statut >= 3 )); then
        sortir $CRITICAL "CRITICAL - Bridage thermique ${libelles[statut]} (statut ${statut}), température maximale ${max} °C (${nom})" "${perfdata}"
    elif (( statut >= 1 )); then
        sortir $WARNING "WARNING - Bridage thermique ${libelles[statut]} (statut ${statut}), température maximale ${max} °C (${nom})" "${perfdata}"
    fi
    evaluer "${max}" "Température maximale ${max} °C (${nom}), aucun bridage" "${perfdata}"
}

mode_stockage() {
    local ligne total utilise libre pct
    ligne=$(executer "df -k ${CHEMIN}" | tail -1)
    read -r _ total utilise libre pct _ <<< "${ligne}"
    pct=${pct%\%}
    [[ "${pct}" =~ ^[0-9]+$ ]] || sortir $UNKNOWN "UNKNOWN - Occupation de ${CHEMIN} illisible"
    evaluer "${pct}" "${CHEMIN} occupé à ${pct} % ($(( utilise / 1048576 )) Go / $(( total / 1048576 )) Go, $(( libre / 1048576 )) Go libres)" \
        "'occupation'=${pct}%;${WARN};${CRIT};0;100 'utilise'=$(( utilise * 1024 ))B;;;0;$(( total * 1024 ))"
}

mode_memoire() {
    local infos total disponible pct
    infos=$(executer "cat /proc/meminfo")
    total=$(echo "${infos}" | awk '/^MemTotal:/ {print $2}')
    disponible=$(echo "${infos}" | awk '/^MemAvailable:/ {print $2}')
    [[ "${total}" =~ ^[0-9]+$ ]] && [[ "${disponible}" =~ ^[0-9]+$ ]] \
        || sortir $UNKNOWN "UNKNOWN - /proc/meminfo illisible"
    pct=$(( (total - disponible) * 100 / total ))
    evaluer "${pct}" "Mémoire utilisée ${pct} % ($(( (total - disponible) / 1024 )) Mo / $(( total / 1024 )) Mo)" \
        "'memoire'=${pct}%;${WARN};${CRIT};0;100 'disponible'=$(( disponible * 1024 ))B;;;0;$(( total * 1024 ))"
}

mode_uptime() {
    local secondes jours heures minutes texte raison
    secondes=$(executer "cat /proc/uptime" | awk '{print int($1)}')
    [[ "${secondes}" =~ ^[0-9]+$ ]] || sortir $UNKNOWN "UNKNOWN - /proc/uptime illisible"
    jours=$(( secondes / 86400 ))
    heures=$(( secondes % 86400 / 3600 ))
    minutes=$(( secondes % 3600 / 60 ))

    # Un plantage du système ressemble, devant l'écran, à la fermeture brutale de
    # l'application en cours : seule la raison du démarrage suivant le révèle
    raison=$(executer "getprop sys.boot.reason.last")
    [[ -z "${raison}" ]] && raison=$(executer "getprop sys.boot.reason")
    texte="Démarré depuis ${jours} j ${heures} h ${minutes} min (raison : ${raison:-inconnue})"
    local perfdata="'uptime'=${secondes}s;;;0"

    if [[ "${raison}" =~ panic|watchdog|fatal|thermal ]] && (( CRIT > 0 && secondes < CRIT * 3600 )); then
        sortir $CRITICAL "CRITICAL - Redémarrage après plantage du système : ${texte}" "${perfdata}"
    fi
    (( secondes < WARN * 60 )) && sortir $WARNING "WARNING - Redémarrage récent : ${texte}" "${perfdata}"
    sortir $OK "OK - ${texte}" "${perfdata}"
}

mode_reseau() {
    local reseau etat adresse
    # Android 11 refuse au shell ADB la lecture de /sys/class/net et le netlink
    # de « ip link » : l'état vient du gestionnaire de connectivité
    reseau=$(executer "dumpsys connectivity" | grep 'NetworkAgentInfo{' | grep -m1 "InterfaceName: ${INTERFACE} ")
    adresse=$(executer "ip -4 -o addr show ${INTERFACE}" | awk '{print $4}' | head -1)
    if [[ -z "${reseau}" ]]; then
        sortir $CRITICAL "CRITICAL - Aucun réseau actif sur l'interface ${INTERFACE}" "'lien'=0;;;0;1"
    fi
    etat=$(echo "${reseau}" | grep -oE 'state: [A-Z_/]+' | head -1 | cut -d' ' -f2)
    if [[ "${etat}" != "CONNECTED/CONNECTED" ]]; then
        sortir $CRITICAL "CRITICAL - Interface ${INTERFACE} : ${etat:-état inconnu}" "'lien'=0;;;0;1"
    fi

    # Erreurs matérielles (CRC, trames, débordements) : cumulées depuis le
    # démarrage, seules les nouvelles depuis le contrôle précédent comptent
    local compteurs erreurs precedent nouvelles=0 fichier
    # Champs : réception errs fifo frame ($4 $6 $7), émission errs fifo carrier ($12 $14 $16)
    compteurs=$(executer "cat /proc/net/dev" | sed 's/:/: /' \
        | awk -v i="${INTERFACE}:" '$1 == i {print $4 + $6 + $7 + $12 + $14 + $16}')
    if [[ "${compteurs}" =~ ^[0-9]+$ ]]; then
        erreurs=${compteurs}
        if [[ -w "${ETAT_DIR}" ]]; then
            fichier="${ETAT_DIR}/check_androidtv_adb_${HOST}_${INTERFACE}.erreurs"
        else
            fichier="/tmp/check_androidtv_adb_${HOST}_${INTERFACE}.erreurs"
        fi
        precedent=$(cat "${fichier}" 2>/dev/null)
        # Un compteur qui recule signale un redémarrage de l'appareil
        [[ "${precedent}" =~ ^[0-9]+$ ]] && (( erreurs >= precedent )) && nouvelles=$(( erreurs - precedent ))
        echo "${erreurs}" > "${fichier}" 2>/dev/null
    else
        erreurs=0
    fi

    local perfdata="'lien'=1;;;0;1 'erreurs_nouvelles'=${nouvelles};${WARN};${CRIT};0 'erreurs_cumulees'=${erreurs}c;;;0"
    local texte="Interface ${INTERFACE} connectée${adresse:+, ${adresse}}, ${nouvelles} nouvelle(s) erreur(s) (${erreurs} depuis le démarrage)"
    if (( CRIT > 0 && nouvelles >= CRIT )); then
        sortir $CRITICAL "CRITICAL - ${texte}" "${perfdata}"
    elif (( WARN > 0 && nouvelles >= WARN )); then
        sortir $WARNING "WARNING - ${texte}" "${perfdata}"
    fi
    sortir $OK "OK - ${texte}" "${perfdata}"
}

mode_veille() {
    local etat application eveille=0
    etat=$(executer "dumpsys power" | grep -oE 'mWakefulness=[A-Za-z]+' | head -1 | cut -d= -f2)
    [[ -z "${etat}" ]] && sortir $UNKNOWN "UNKNOWN - État d'éveil illisible (dumpsys power)"
    if [[ "${etat}" == "Awake" ]]; then
        eveille=1
        application=$(executer "dumpsys activity activities" \
            | grep -m1 -E 'mResumedActivity|topResumedActivity' \
            | grep -oE ' [a-zA-Z0-9_.]+/' | head -1 | tr -d ' /')
        sortir $OK "OK - Éveillé${application:+, au premier plan : ${application}}" "'eveille'=${eveille};;;0;1"
    fi
    case "${etat}" in
        Dreaming) sortir $OK "OK - Écran de veille actif" "'eveille'=${eveille};;;0;1" ;;
        Asleep)   sortir $OK "OK - En veille" "'eveille'=${eveille};;;0;1" ;;
        *)        sortir $OK "OK - En veille (${etat})" "'eveille'=${eveille};;;0;1" ;;
    esac
}

mode_version() {
    local modele android build kodi
    modele=$(executer "getprop ro.product.model")
    android=$(executer "getprop ro.build.version.release")
    build=$(executer "getprop ro.build.display.id")
    kodi=$(executer "dumpsys package ${PAQUET}" | grep -m1 -oE 'versionName=[^ ]+' | cut -d= -f2)
    [[ -z "${android}" ]] && sortir $UNKNOWN "UNKNOWN - Propriétés système illisibles"
    local correctifs date_build
    correctifs=$(executer "getprop ro.build.version.security_patch")
    date_build=$(date -d "@$(executer "getprop ro.build.date.utc")" '+%d/%m/%Y' 2>/dev/null)
    sortir $OK "OK - ${modele}, Android ${android}, build ${build}${date_build:+ du ${date_build}}, correctifs de sécurité ${correctifs:-inconnus}, Kodi ${kodi:-absent}"
}

mode_kodi_lecture() {
    local seuil_date lignes nb dernier

    if ! executer "ls ${JOURNAUX_KODI}/kodi.log" | grep -q "kodi.log"; then
        sortir $UNKNOWN "UNKNOWN - Journal Kodi introuvable (${JOURNAUX_KODI}/kodi.log)"
    fi
    seuil_date=$(date -d "@$(( $(date +%s) - FENETRE * 3600 ))" '+%F %T')
    # Ouverture refusée (fichier déplacé ou renommé, partage SMB injoignable,
    # droits) ou lecteur incapable de démarrer : ce que l'on voit à l'écran
    lignes=$(executer "grep -hE 'InputStream: Error opening|OpenInputStream - error|CSMBFile::Open - failed|Playback failed|PlayFile.*failed|CDVDDemuxFFmpeg::Open - error' ${JOURNAUX_KODI}/kodi.old.log ${JOURNAUX_KODI}/kodi.log" \
        | awk -v s="${seuil_date}" 'substr($0, 1, 19) >= s')

    if [[ -z "${lignes}" ]]; then
        sortir $OK "OK - Kodi : aucun échec d'ouverture de fichier sur ${FENETRE} h" "'echecs_ouverture'=0;${WARN};${CRIT};0"
    fi
    nb=$(echo "${lignes}" | wc -l)
    # Nom du dernier fichier en cause, sans son chemin
    dernier=$(echo "${lignes}" | tail -1 | grep -oE '(smb|nfs|https?|file)://[^ ]+.*|/storage/.*' | sed -E 's#.*/##' | cut -c1-90)
    evaluer "${nb}" "Kodi : ${nb} fichier(s) impossible(s) à ouvrir sur ${FENETRE} h${dernier:+ (dernier : ${dernier})}" \
        "'echecs_ouverture'=${nb};${WARN};${CRIT};0"
}

mode_kodi_maj() {
    local installee installeur abi liste derniere source
    installee=$(executer "dumpsys package ${PAQUET}" | grep -m1 -oE 'versionName=[0-9.]+' | cut -d= -f2)
    [[ -z "${installee}" ]] && sortir $UNKNOWN "UNKNOWN - Kodi (${PAQUET}) absent de ${HOST}"
    installeur=$(executer "dumpsys package ${PAQUET}" | grep -m1 -oE 'installerPackageName=[A-Za-z0-9._]+' | cut -d= -f2)

    # Le Play Store diffuse les versions avec des mois de retard sur le miroir
    # (21.3 publiée le 13/12/2025 sur le miroir, absente du Store en 10/2026) :
    # comparer au miroir signalerait une mise à jour impossible à installer
    if [[ "${installeur}" == "com.android.vending" ]]; then
        source="Play Store"
        liste=$(curl -sSL -m 15 -A 'Mozilla/5.0' "${PLAY_STORE}?id=${PAQUET}&hl=fr" 2>/dev/null)
        [[ -z "${liste}" ]] && sortir $UNKNOWN "UNKNOWN - Page Play Store de ${PAQUET} illisible"
        # Version courante suivie du SDK cible : [[["21.2"]],[[[34]]
        derniere=$(echo "${liste}" | grep -m1 -oE '\[\[\["[0-9]+(\.[0-9]+)+"\]\],\[\[\[[0-9]+\]\]' | grep -oE '[0-9]+(\.[0-9]+)+' | head -1)
        [[ -z "${derniere}" ]] && sortir $UNKNOWN "UNKNOWN - Version de ${PAQUET} introuvable sur le Play Store"
    else
        source="mirrors.kodi.tv"
        # L'APK publiée dépend de l'architecture installée (arm64-v8a ou armeabi-v7a)
        abi=$(executer "dumpsys package ${PAQUET}" | grep -m1 -oE 'primaryCpuAbi=[a-z0-9_-]+' | cut -d= -f2)
        [[ -z "${abi}" || "${abi}" == "null" ]] && abi=$(executer "getprop ro.product.cpu.abi")

        liste=$(curl -sS -m 15 "${MIROIR_KODI}/${abi}/" 2>/dev/null)
        [[ -z "${liste}" ]] && sortir $UNKNOWN "UNKNOWN - Liste des versions de Kodi illisible (${MIROIR_KODI}/${abi}/)"
        # Seules les versions stables : chiffres et points, nom de code en lettres seules
        derniere=$(echo "${liste}" | grep -oE "kodi-[0-9]+(\.[0-9]+)+-[A-Za-z]+-${abi}\.apk" \
            | sed -E 's/^kodi-([0-9.]+)-.*/\1/' | sort -uV | tail -1)
        [[ -z "${derniere}" ]] && sortir $UNKNOWN "UNKNOWN - Aucune version stable trouvée pour ${abi}"
    fi

    if [[ "$(printf '%s\n%s\n' "${installee}" "${derniere}" | sort -V | tail -1)" != "${installee}" ]]; then
        sortir $WARNING "WARNING - Kodi ${installee} installé, ${derniere} disponible (${source})"
    fi
    sortir $OK "OK - Kodi ${installee} à jour (dernière version ${source} : ${derniere})"
}

mode_applis_plantages() {
    local exits limite liste nb=0 principales
    exits=$(executer "dumpsys activity exit-info")
    [[ -z "${exits}" ]] && sortir $UNKNOWN "UNKNOWN - Historique des arrêts illisible (dumpsys activity exit-info)"
    limite=$(date -d "@$(( $(date +%s) - FENETRE * 3600 ))" '+%F %T')

    # Une ligne par arrêt fautif : paquet|date|nature. Raisons d'Android :
    # 4 plantage Java, 5 plantage natif, 6 ANR, 7 échec au démarrage ; 2 et 3
    # (tué par signal, manque de mémoire) seulement si l'application était à
    # l'écran (importance 100) : les services Google en tâche de fond (125)
    # sont arrêtés plusieurs fois par jour, c'est le ménage normal du système.
    liste=$(echo "${exits}" | awk -v limite="${limite}" -v kodi="${PAQUET}" '
        function vider() {
            if (ts != "" && substr(ts, 1, 19) >= limite && paquet != kodi) {
                if (code == 4) nature = "plantage"
                else if (code == 5) nature = "plantage natif"
                else if (code == 6) nature = "ANR"
                else if (code == 7) nature = "échec au démarrage"
                else if ((code == 2 || code == 3) && imp != "" && imp + 0 <= 100) nature = "tuée à l\047écran"
                else nature = ""
                if (nature != "") print paquet "|" ts "|" nature
            }
            ts = code = imp = ""
        }
        /^  package: /       { vider(); paquet = $2 }
        /ApplicationExitInfo #/ { vider() }
        /^ *timestamp=/      { sub(/^ *timestamp=/, ""); ts = $0 }
        /^ *reason=/         { sub(/^ *reason=/, ""); code = $1 + 0 }
        /^ *importance=/     { sub(/^ *importance=/, ""); imp = $0 }
        END { vider() }')
    if [[ -n "${EXCLUSION}" ]] && [[ -n "${liste}" ]]; then
        liste=$(echo "${liste}" | grep -vE -- "^(${EXCLUSION})\|")
    fi

    [[ -n "${liste}" ]] && nb=$(echo "${liste}" | wc -l)
    local perfdata="'plantages_applications'=${nb};${WARN};${CRIT};0"
    (( nb == 0 )) && sortir $OK "OK - Aucun plantage d'application sur ${FENETRE} h (hors Kodi)" "${perfdata}"

    principales=$(echo "${liste}" | awk -F'|' '{n[$1 " (" $3 ")"]++} END {for (k in n) print n[k] "\t" k}' \
        | sort -rn | head -4 | awk -F'\t' '{printf "%s%s ×%d", (NR > 1 ? ", " : ""), $2, $1}')
    evaluer "${nb}" "${nb} plantage(s) d'application sur ${FENETRE} h (hors Kodi) : ${principales}" "${perfdata}"
}

mode_systeme_alertes() {
    local dropbox limite graves nb_graves=0 nb_wtf=0 detail
    dropbox=$(executer "dumpsys dropbox")
    [[ -z "${dropbox}" ]] && sortir $UNKNOWN "UNKNOWN - Journal des incidents illisible (dumpsys dropbox)"
    limite=$(date -d "@$(( $(date +%s) - FENETRE * 3600 ))" '+%F %T')

    # Entrées « AAAA-MM-JJ HH:MM:SS étiquette (…) » de la fenêtre. Les erreurs
    # *_wtf (« ne devrait jamais arriver ») sont fréquentes et bénignes sur la
    # Shield : comptées pour la métrologie, sans alerte.
    local entrees
    entrees=$(echo "${dropbox}" | grep -E '^20[0-9]{2}-[0-9]{2}-[0-9]{2} [0-9:]{8} [A-Za-z_]+ ' \
        | awk -v s="${limite}" 'substr($0, 1, 19) >= s {print $3}')
    graves=$(echo "${entrees}" | grep -E '^(system_server_(crash|native_crash|watchdog|anr|lowmem)|system_app_(crash|native_crash|anr)|SYSTEM_LAST_KMSG|SYSTEM_RESTART)$')

    # Android écrit un tombstone pour tout plantage natif, applications comprises
    # (Kodi à chaque fermeture) : seuls ceux des processus système sont retenus
    local paquets tombstones
    if echo "${entrees}" | grep -q '^SYSTEM_TOMBSTONE$'; then
        paquets=$(executer "pm list packages" | sed 's/^package://')
        tombstones=$(executer "dumpsys dropbox --print SYSTEM_TOMBSTONE" | awk -v s="${limite}" '
            /^20[0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9:]+ SYSTEM_TOMBSTONE/ { date = substr($0, 1, 19) }
            />>> .* <<</ && date >= s { sub(/.*>>> /, ""); sub(/ <<<.*/, ""); print; date = "" }' \
            | while read -r processus; do
                  grep -qxF -- "${processus%%:*}" <<< "${paquets}" || echo "SYSTEM_TOMBSTONE(${processus##*/})"
              done)
        [[ -n "${tombstones}" ]] && graves=$(printf '%s\n%s' "${graves}" "${tombstones}" | grep -v '^$')
    fi
    [[ -n "${graves}" ]] && nb_graves=$(echo "${graves}" | wc -l)
    nb_wtf=$(echo "${entrees}" | grep -c '_wtf$')

    local perfdata="'incidents_graves'=${nb_graves};${WARN};${CRIT};0 'wtf'=${nb_wtf};;;0"
    (( nb_graves == 0 )) && sortir $OK "OK - Aucun plantage de composant système sur ${FENETRE} h (${nb_wtf} avertissement(s) internes)" "${perfdata}"
    detail=$(echo "${graves}" | sort | uniq -c | sort -rn | awk '{printf "%s%s ×%d", (NR > 1 ? ", " : ""), $2, $1}')
    evaluer "${nb_graves}" "${nb_graves} plantage(s) de composant système sur ${FENETRE} h : ${detail}" "${perfdata}"
}

mode_acces_nas() {
    local cible_hote="${NAS%:*}" cible_port="${NAS##*:}" retour
    # nc de toybox : -w borne la connexion, l'entrée vide referme aussitôt
    retour=$(executer "nc -w 5 ${cible_hote} ${cible_port} </dev/null >/dev/null 2>&1; echo \$?" | tail -1)
    case "${retour}" in
        0)  sortir $OK "OK - ${HOST} joint ${cible_hote}:${cible_port}" "'acces'=1;;;0;1" ;;
        "") sortir $UNKNOWN "UNKNOWN - Test de connexion impossible sur ${HOST}" ;;
        *)  sortir $CRITICAL "CRITICAL - ${HOST} ne joint pas ${cible_hote}:${cible_port}" "'acces'=0;;;0;1" ;;
    esac
}

mode_hdmi() {
    local affichage info etat mode_id mode largeur hauteur frequence types hdr="" t
    affichage=$(executer "dumpsys display")
    info=$(echo "${affichage}" | grep -m1 -E 'DisplayDeviceInfo\{"')
    [[ -z "${info}" ]] && sortir $UNKNOWN "UNKNOWN - Informations d'affichage illisibles (dumpsys display)"

    etat=$(echo "${info}" | grep -oE 'state [A-Z]+' | cut -d' ' -f2)
    mode_id=$(echo "${info}" | grep -oE 'modeId [0-9]+' | cut -d' ' -f2)
    mode=$(echo "${info}" | grep -oE "\{id=${mode_id}, width=[0-9]+, height=[0-9]+, fps=[0-9.]+" | head -1)
    largeur=$(echo "${mode}" | grep -oE 'width=[0-9]+' | cut -d= -f2)
    hauteur=$(echo "${mode}" | grep -oE 'height=[0-9]+' | cut -d= -f2)
    frequence=$(echo "${mode}" | grep -oE 'fps=[0-9.]+' | cut -d= -f2)
    [[ -n "${frequence}" ]] && frequence=$(printf '%.2f' "${frequence}")

    # Types HDR d'Android : 1 Dolby Vision, 2 HDR10, 3 HLG, 4 HDR10+
    types=$(echo "${info}" | grep -oE 'mSupportedHdrTypes=\[[0-9, ]*\]' | grep -oE '[0-9]+')
    local noms=("" "Dolby Vision" "HDR10" "HLG" "HDR10+")
    for t in ${types}; do
        hdr+="${hdr:+, }${noms[t]:-type ${t}}"
    done

    local texte="${largeur:-?}x${hauteur:-?} à ${frequence:-?} Hz, HDR : ${hdr:-aucun}"
    local perfdata
    perfdata="'ecran_allume'=$([[ "${etat}" == "ON" ]] && echo 1 || echo 0);;;0;1 'frequence'=${frequence:-0}Hz;;;0"
    if [[ "${etat}" != "ON" ]]; then
        sortir $OK "OK - Écran éteint (dernier mode ${texte})" "${perfdata}"
    fi
    # Un écran éteint n'annonce pas toujours ses capacités : le HDR n'est jugé qu'allumé
    if [[ "${WARN}" == "hdr" ]] && [[ -z "${hdr}" ]]; then
        sortir $WARNING "WARNING - Écran allumé sans HDR annoncé : ${texte} (EDID de la chaîne HDMI)" "${perfdata}"
    fi
    sortir $OK "OK - Écran allumé, ${texte}" "${perfdata}"
}

mode_kodi_cache() {
    local racine="/sdcard/Android/data/${PAQUET}/files/.kodi" tailles total miniatures bases
    tailles=$(executer "du -sk ${racine} ${racine}/userdata/Thumbnails ${racine}/userdata/Database 2>/dev/null")
    total=$(echo "${tailles}" | awk -v r="${racine}" '$2 == r {print $1}')
    [[ "${total}" =~ ^[0-9]+$ ]] || sortir $UNKNOWN "UNKNOWN - Données de Kodi introuvables (${racine})"
    miniatures=$(echo "${tailles}" | awk '$2 ~ /Thumbnails$/ {print $1}')
    bases=$(echo "${tailles}" | awk '$2 ~ /Database$/ {print $1}')
    : "${miniatures:=0}" "${bases:=0}"
    # Seuils en Go, valeur arrondie au Go inférieur pour la comparaison entière
    evaluer "$(( total / 1048576 ))" \
        "Données de Kodi : $(awk -v k="${total}" 'BEGIN {printf "%.1f", k / 1048576}') Go, dont $(awk -v k="${miniatures}" 'BEGIN {printf "%.1f", k / 1048576}') Go de miniatures et $(( bases / 1024 )) Mo de bases" \
        "'kodi_total'=$(( total * 1024 ))B;$(( WARN * 1073741824 ));$(( CRIT * 1073741824 ));0 'miniatures'=$(( miniatures * 1024 ))B;;;0 'bases'=$(( bases * 1024 ))B;;;0"
}

mode_kodi_addons() {
    local seuil_date erreurs nb=0 detail
    if ! executer "ls ${JOURNAUX_KODI}/kodi.log" | grep -q "kodi.log"; then
        sortir $UNKNOWN "UNKNOWN - Journal Kodi introuvable (${JOURNAUX_KODI}/kodi.log)"
    fi
    seuil_date=$(date -d "@$(( $(date +%s) - FENETRE * 3600 ))" '+%F %T')

    # Une erreur d'extension tient sur plusieurs lignes (trace Python sans
    # horodatage) : chaque ligne hérite de l'entrée qui la précède, puis on
    # relève l'identifiant d'extension cité. Filtré sur l'appareil (awk), le
    # journal pouvant peser plusieurs Mo.
    erreurs=$(executer "cat ${JOURNAUX_KODI}/kodi.old.log ${JOURNAUX_KODI}/kodi.log 2>/dev/null | awk -v s='${seuil_date}' '
        /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] / { n++; actif = (substr(\$0, 1, 19) >= s && \$0 ~ / (error|fatal) </) }
        actif {
            ligne = \$0
            while (match(ligne, /(script|plugin|service|metadata|weather|skin|context|resource|repository|module|screensaver|pvr|inputstream)\\.[A-Za-z0-9._-]+/)) {
                id = substr(ligne, RSTART, RLENGTH); sub(/[.]+\$/, \"\", id)
                if (!vu[n \" \" id]++) print id
                ligne = substr(ligne, RSTART + RLENGTH)
            }
        }'")
    if [[ -n "${EXCLUSION}" ]] && [[ -n "${erreurs}" ]]; then
        erreurs=$(echo "${erreurs}" | grep -vE -- "${EXCLUSION}")
    fi
    [[ -n "${erreurs}" ]] && nb=$(echo "${erreurs}" | wc -l)

    local perfdata="'erreurs_extensions'=${nb};${WARN};${CRIT};0"
    (( nb == 0 )) && sortir $OK "OK - Aucune erreur d'extension Kodi sur ${FENETRE} h" "${perfdata}"
    detail=$(echo "${erreurs}" | sort | uniq -c | sort -rn | head -4 | awk '{printf "%s%s ×%d", (NR > 1 ? ", " : ""), $2, $1}')
    evaluer "${nb}" "${nb} erreur(s) d'extension Kodi sur ${FENETRE} h : ${detail}" "${perfdata}"
}

# Imports récents d'une application *arr, une ligne « epoch<TAB>fichier<TAB>libellé »,
# seul le dernier import de chaque élément étant gardé (les mises à niveau
# remplacent le fichier précédent, qui n'existe plus)
imports_arr() {
    local appli="$1" cible="$2" depuis="$3" cle filtre reponse
    # shellcheck source=/dev/null
    [[ -r "${CREDENTIALS_ARR}" ]] && source "${CREDENTIALS_ARR}"
    if [[ "${appli}" == "radarr" ]]; then
        cle="${RADARR_KEY:-}"
        filtre='group_by(.movieId) | map(max_by(.date)) | .[] | [.date, .data.importedPath, (.movie.title // "film")] | @tsv'
    else
        cle="${SONARR_KEY:-}"
        filtre='group_by(.episodeId) | map(max_by(.date)) | .[] | [.date, .data.importedPath, ((.series.title // "série") + " S" + (.episode.seasonNumber | tostring) + "E" + (.episode.episodeNumber | tostring))] | @tsv'
    fi
    [[ -z "${cle}" ]] && return 1
    reponse=$(curl -sS -m 20 --config <(option_curl header "X-Api-Key: ${cle}") \
        "http://${cible}/api/v3/history/since?date=${depuis}&eventType=downloadFolderImported&includeMovie=true&includeSeries=true&includeEpisode=true" 2>/dev/null)
    jq -e 'type == "array"' <<< "${reponse}" &>/dev/null || return 1
    jq -r "${filtre}" <<< "${reponse}" 2>/dev/null \
        | while IFS=$'\t' read -r quand fichier libelle; do
              printf '%s\t%s\t%s\n' "$(date -d "${quand}" +%s)" "${fichier##*/}" "${libelle}"
          done
}

mode_kodi_bibliotheque() {
    local dossier_bases="/sdcard/Android/data/${PAQUET}/files/.kodi/userdata/Database"
    local base meta dossier cache films episodes series dernier
    base=$(executer "ls ${dossier_bases}" | grep -E '^MyVideos[0-9]+\.db$' | sort -V | tail -1)
    [[ -z "${base}" ]] && sortir $UNKNOWN "UNKNOWN - Base vidéo de Kodi introuvable (${dossier_bases})"

    # La base (100 Mo et plus) n'est recopiée que si sa taille ou sa date a changé
    meta=$(executer "stat -c %s.%Y ${dossier_bases}/${base}")
    if [[ -w "${ETAT_DIR}" ]]; then dossier="${ETAT_DIR}"; else dossier="/tmp"; fi
    cache="${dossier}/check_androidtv_adb_${HOST}_${base}"
    if [[ ! -s "${cache}" ]] || [[ "$(cat "${cache}.meta" 2>/dev/null)" != "${meta}" ]]; then
        if ! timeout 35 adb -s "${CIBLE}" pull "${dossier_bases}/${base}" "${cache}.tmp" >/dev/null 2>&1; then
            rm -f "${cache}.tmp"
            sortir $UNKNOWN "UNKNOWN - Copie de la base Kodi ${base} impossible"
        fi
        mv -f "${cache}.tmp" "${cache}" && echo "${meta}" > "${cache}.meta"
        # Ancienne version de schéma laissée par une mise à jour de Kodi
        find "${dossier}" -maxdepth 1 -name "check_androidtv_adb_${HOST}_MyVideos*.db*" \
            ! -name "check_androidtv_adb_${HOST}_${base}*" -delete 2>/dev/null
    fi

    requete() { sqlite3 -readonly "${cache}" "$1" 2>/dev/null; }
    films=$(requete "select count(*) from movie")
    if ! [[ "${films}" =~ ^[0-9]+$ ]]; then
        # Copie prise pendant une écriture de Kodi : on la refera au prochain contrôle
        rm -f "${cache}.meta"
        sortir $UNKNOWN "UNKNOWN - Base Kodi ${base} illisible (copiée pendant une écriture ?)"
    fi
    episodes=$(requete "select count(*) from episode")
    series=$(requete "select count(*) from tvshow")
    dernier=$(requete "select max(f.dateAdded) from files f where f.idFile in (select idFile from movie union select idFile from episode)")
    [[ -n "${dernier}" ]] && dernier=$(date -d "${dernier}" "+%d/%m/%Y" 2>/dev/null)
    local texte="${films} films, ${series} séries (${episodes} épisodes), dernier ajout le ${dernier:-inconnu}"
    local perfdata_base="'films'=${films};;;0 'episodes'=${episodes};;;0"

    if [[ -z "${RADARR}${SONARR}" ]]; then
        sortir $OK "OK - Bibliothèque Kodi : ${texte}" "${perfdata_base}"
    fi

    # Kodi met sa bibliothèque à jour à son lancement : seuls les imports
    # antérieurs à son dernier démarrage auraient dû y entrer
    local demarrage
    demarrage=$(executer "head -1 ${JOURNAUX_KODI}/kodi.log" | LC_ALL=C sed 's/^\xEF\xBB\xBF//' | cut -c1-19)
    demarrage=$(vers_epoch "${demarrage}")
    [[ -z "${demarrage}" ]] && sortir $UNKNOWN "UNKNOWN - Date du dernier lancement de Kodi illisible (kodi.log)"

    local depuis fichiers_kodi imports="" manquants="" nb=0 quand fichier libelle
    depuis=$(date -u -d "@$(( $(date +%s) - FENETRE * 3600 ))" +%FT%TZ)
    fichiers_kodi=$(requete "select strFilename from files")
    if [[ -n "${RADARR}" ]]; then
        imports+=$(imports_arr radarr "${RADARR}" "${depuis}") || sortir $UNKNOWN "UNKNOWN - Radarr (${RADARR}) sans réponse, ou RADARR_KEY absente ou refusée (${CREDENTIALS_ARR})"
        imports+=$'\n'
    fi
    if [[ -n "${SONARR}" ]]; then
        imports+=$(imports_arr sonarr "${SONARR}" "${depuis}") || sortir $UNKNOWN "UNKNOWN - Sonarr (${SONARR}) sans réponse, ou SONARR_KEY absente ou refusée (${CREDENTIALS_ARR})"
    fi
    while IFS=$'\t' read -r quand fichier libelle; do
        [[ "${quand}" =~ ^[0-9]+$ ]] || continue
        (( quand < demarrage )) || continue
        grep -qxF -- "${fichier}" <<< "${fichiers_kodi}" && continue
        (( nb++ ))
        manquants+="${manquants:+, }${libelle}"
    done <<< "${imports}"

    local perfdata="${perfdata_base} 'absents'=${nb};${WARN};${CRIT};0"
    local lancement
    lancement=$(date -d "@${demarrage}" '+%d/%m %H:%M')
    (( nb == 0 )) && sortir $OK "OK - Bibliothèque Kodi à jour (lancé le ${lancement}) : ${texte}" "${perfdata}"
    evaluer "${nb}" "${nb} import(s) absent(s) de la bibliothèque Kodi (lancé le ${lancement}) : ${manquants}" "${perfdata}"
}

mode_kodi_en_lecture() {
    local premier requete reponse video pause materiel titre codec hdr largeur hauteur ips decodeur
    premier=$(executer "dumpsys activity activities" \
        | grep -m1 -E 'mResumedActivity|topResumedActivity' | grep -oE ' [a-zA-Z0-9_.]+/' | head -1 | tr -d ' /')
    if [[ "${premier}" != "${PAQUET}" ]]; then
        sortir $OK "OK - Kodi n'est pas à l'écran (${premier:-aucune application})" "'lecture'=0;;;0;1"
    fi

    # L'API ne répond que Kodi à l'écran ; elle garde la connexion ouverte,
    # d'où la limite de durée posée sur nc
    requete='[{"jsonrpc":"2.0","id":1,"method":"XBMC.GetInfoBooleans","params":{"booleans":["Player.HasVideo","Player.Paused","Player.Process(videohwdecoder)"]}},{"jsonrpc":"2.0","id":2,"method":"XBMC.GetInfoLabels","params":{"labels":["VideoPlayer.Title","VideoPlayer.VideoCodec","VideoPlayer.HdrType","Player.Process(videowidth)","Player.Process(videoheight)","Player.Process(videofps)","Player.Process(videodecoder)"]}}]'
    reponse=$(executer "echo '${requete}' | timeout 3 nc 127.0.0.1 9090")
    if [[ -z "${reponse}" ]] || ! echo "${reponse}" | jq -e 'type == "array"' &>/dev/null; then
        sortir $UNKNOWN "UNKNOWN - API de Kodi muette : activer Paramètres > Services > Contrôle > Autoriser le contrôle à distance par des applications de ce système"
    fi
    lire() { echo "${reponse}" | jq -r ".[] | select(.id == $1) | .result[\"$2\"] // empty"; }
    video=$(lire 1 "Player.HasVideo")
    [[ "${video}" != "true" ]] && sortir $OK "OK - Kodi à l'écran, aucune vidéo en lecture" "'lecture'=0;;;0;1"

    pause=$(lire 1 "Player.Paused")
    materiel=$(lire 1 "Player.Process(videohwdecoder)")
    titre=$(lire 2 "VideoPlayer.Title" | cut -c1-60)
    codec=$(lire 2 "VideoPlayer.VideoCodec")
    hdr=$(lire 2 "VideoPlayer.HdrType")
    largeur=$(lire 2 "Player.Process(videowidth)" | tr -d ' ,.')
    hauteur=$(lire 2 "Player.Process(videoheight)" | tr -d ' ,.')
    ips=$(lire 2 "Player.Process(videofps)")
    decodeur=$(lire 2 "Player.Process(videodecoder)")

    local hdr_ecran
    hdr_ecran=$(executer "dumpsys display" | grep -m1 -E 'DisplayDeviceInfo\{"' \
        | grep -oE 'mSupportedHdrTypes=\[[0-9, ]*\]' | grep -oE '[0-9]+' | tr '\n' ' ')

    local texte

    texte="« ${titre:-sans titre} »$([[ "${pause}" == "true" ]] && echo " (en pause)") : ${largeur:-?}x${hauteur:-?} ${codec}${ips:+ à ${ips} i/s}, HDR ${hdr:-aucun}, décodage $([[ "${materiel}" == "true" ]] && echo matériel || echo logiciel)${decodeur:+ (${decodeur})}"
    local perfdata
    perfdata="'lecture'=1;;;0;1 'decodage_materiel'=$([[ "${materiel}" == "true" ]] && echo 1 || echo 0);;;0;1"
    local alertes=""
    [[ "${materiel}" != "true" ]] && alertes+="décodage logiciel (saccades probables) / "
    [[ -n "${hdr}" ]] && [[ -z "${hdr_ecran// /}" ]] && alertes+="film HDR sur un écran qui n'annonce aucun HDR (lu en SDR) / "
    [[ -n "${alertes}" ]] && sortir $WARNING "WARNING - ${alertes}${texte}" "${perfdata}"
    sortir $OK "OK - Lecture ${texte}" "${perfdata}"
}

mode_internet() {
    local retour
    # ping de toybox : 0 réponse reçue, 1 aucune réponse, 2 nom introuvable
    retour=$(executer "ping -c 2 -W 3 ${NAS} >/dev/null 2>&1; echo \$?" | tail -1)
    case "${retour}" in
        0) sortir $OK "OK - ${HOST} résout et joint ${NAS}" "'internet'=1;;;0;1" ;;
        2) sortir $CRITICAL "CRITICAL - ${HOST} ne résout pas ${NAS} (DNS)" "'internet'=0;;;0;1" ;;
        1) sortir $CRITICAL "CRITICAL - ${HOST} résout ${NAS} mais n'obtient aucune réponse" "'internet'=0;;;0;1" ;;
        *) sortir $UNKNOWN "UNKNOWN - Test d'accès Internet impossible sur ${HOST}" ;;
    esac
}

mode_telecommande() {
    local bluetooth appairees connectees="" nb=0 adresse etat nom derniere
    bluetooth=$(executer "dumpsys bluetooth_manager")
    [[ -z "${bluetooth}" ]] && sortir $UNKNOWN "UNKNOWN - État Bluetooth illisible (dumpsys bluetooth_manager)"
    # Appareils appairés « ADRESSE [ LE ] Nom » dont le nom désigne une télécommande
    appairees=$(echo "${bluetooth}" | grep -E '^ +([0-9A-F]{2}:){5}[0-9A-F]{2} \[' | grep -iE 'remote|télécommande')
    [[ -z "${appairees}" ]] && sortir $UNKNOWN "UNKNOWN - Aucune télécommande Bluetooth appairée sur ${HOST}"

    # Profil HID : « ADRESSE : état », 2 = connecté
    while read -r adresse _ etat; do
        [[ "${etat}" == "2" ]] || continue
        nom=$(echo "${appairees}" | grep -F "${adresse}" | sed -E 's/.*\] *//' | head -1)
        [[ -z "${nom}" ]] && continue
        (( nb++ ))
        connectees+="${connectees:+, }${nom}"
    done < <(echo "${bluetooth}" | sed -n '/HidHostService/,/^ *$/p' | grep -E '^ +([0-9A-F]{2}:){5}[0-9A-F]{2} : [0-9]+$')

    derniere=$(echo "${bluetooth}" | grep -m1 -E '^ +[0-9]{2}-[0-9]{2} [0-9:.]+ +CONNECTED' | awk '{split($1, d, "-"); print d[2] "/" d[1], substr($2, 1, 5)}')
    local perfdata="'telecommandes_connectees'=${nb};;;0"
    (( nb == 0 )) && sortir $WARNING "WARNING - Aucune télécommande connectée (pile vide ?)${derniere:+, dernière connexion le ${derniere}}" "${perfdata}"
    sortir $OK "OK - Télécommande connectée : ${connectees}${derniere:+, dernière connexion le ${derniere}}" "${perfdata}"
}

mode_horloge() {
    local distante locale ecart absolu
    locale=$(date +%s)
    distante=$(executer "date +%s")
    [[ "${distante}" =~ ^[0-9]+$ ]] || sortir $UNKNOWN "UNKNOWN - Heure de l'appareil illisible"
    ecart=$(( distante - locale ))
    absolu=${ecart#-}
    evaluer "${absolu}" "Écart d'horloge de ${ecart} s avec le poller" "'ecart'=${ecart}s;${WARN};${CRIT}"
}

mode_charge() {
    local mesures pct charge
    # Deux relevés de /proc/stat à 2 s d'écart : la part non inactive du temps écoulé
    mesures=$(executer "head -1 /proc/stat; sleep 2; head -1 /proc/stat; cat /proc/loadavg")
    pct=$(echo "${mesures}" | awk '
        /^cpu / { t = 0; for (i = 2; i <= NF; i++) t += $i; inactif = $5 + $6
                  if (n++) { dt = t - t0; printf "%d", (dt > 0 ? 100 * (dt - (inactif - i0)) / dt : 0) } else { t0 = t; i0 = inactif } }')
    charge=$(echo "${mesures}" | tail -1 | awk '{print $1}')
    [[ "${pct}" =~ ^[0-9]+$ ]] || sortir $UNKNOWN "UNKNOWN - /proc/stat illisible"
    evaluer "${pct}" "Processeur occupé à ${pct} %, charge ${charge:-?}" "'cpu'=${pct}%;${WARN};${CRIT};0;100 'charge1'=${charge:-0};;;0"
}

mode_applis_desactivees() {
    local actives installes paquet nb_attendus=0 reactives=""
    local -a liste=()
    actives=$(executer "pm list packages -e" | sed 's/^package://; s/\r$//')
    installes=$(executer "pm list packages" | sed 's/^package://; s/\r$//')
    [[ -z "${installes}" ]] && sortir $UNKNOWN "UNKNOWN - Liste des paquets illisible (pm list packages)"
    IFS=',' read -ra liste <<< "${DESACTIVES}"
    for paquet in "${liste[@]}"; do
        grep -qxF "${paquet}" <<< "${installes}" || continue
        (( nb_attendus++ ))
        grep -qxF "${paquet}" <<< "${actives}" && reactives+="${reactives:+, }${paquet}"
    done
    local nb_reactives=0
    [[ -n "${reactives}" ]] && nb_reactives=$(( $(tr -cd ',' <<< "${reactives}" | wc -c) + 1 ))
    local perfdata="'reactivees'=${nb_reactives};1;;0;${nb_attendus}"
    (( nb_reactives > 0 )) && sortir $WARNING "WARNING - ${nb_reactives} application(s) réactivée(s) (mise à jour système ?) : ${reactives}" "${perfdata}"
    sortir $OK "OK - Aucune réactivation parmi les ${nb_attendus} applications désactivées" "${perfdata}"
}

connecter

case "${MODE}" in
    kodi-plantages) mode_kodi_plantages ;;
    kodi-erreurs)   mode_kodi_erreurs ;;
    temperature)    mode_temperature ;;
    stockage)       mode_stockage ;;
    memoire)        mode_memoire ;;
    uptime)         mode_uptime ;;
    reseau)         mode_reseau ;;
    veille)         mode_veille ;;
    version)        mode_version ;;
    kodi-lecture)   mode_kodi_lecture ;;
    kodi-maj)       mode_kodi_maj ;;
    applis-plantages) mode_applis_plantages ;;
    systeme-alertes)  mode_systeme_alertes ;;
    acces-nas)      mode_acces_nas ;;
    hdmi)           mode_hdmi ;;
    kodi-cache)     mode_kodi_cache ;;
    kodi-addons)    mode_kodi_addons ;;
    kodi-bibliotheque) mode_kodi_bibliotheque ;;
    kodi-en-lecture)   mode_kodi_en_lecture ;;
    internet)       mode_internet ;;
    telecommande)   mode_telecommande ;;
    horloge)        mode_horloge ;;
    charge)         mode_charge ;;
    applis-desactivees) mode_applis_desactivees ;;
esac
