#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_camera_onvif.sh
# Description : Contrôle une caméra ONVIF : service, horloge et flux vidéo
#               réellement servi, sur tous ses profils
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_camera_onvif.sh <ip> [-p <n>] [-f <valeur>] [-d <n>]
#               [-D <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une caméra peut répondre au ping et à sa page web sans plus servir d'image,
# et une horloge fausse retire toute valeur à un enregistrement. La sonde
# demande le flux lui-même, sans le télécharger.
#
# Contrôles :
#   - Caméra injoignable → CRITICAL
#   - Écart d'horloge avec le poller
#   - Flux RTSP refusé, absent ou sans piste vidéo → CRITICAL
#   - Compte refusé → UNKNOWN ; sans compte, seule l'horloge est contrôlée, à
#     moins de donner le flux par -f
#
# Fichier d'identifiants (-C, défaut /etc/centreon/camera_credentials.conf ;
# facultatif) :
#   CAMERA_UTILISATEUR="supervision"
#   CAMERA_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_camera_onvif.sh 192.0.2.10
#
#   Port ONVIF particulier :
#   ./check_camera_onvif.sh 192.0.2.10 -p 8000
#
#   Flux connu, sans passer par ONVIF :
#   ./check_camera_onvif.sh 192.0.2.10 -f rtsp://192.0.2.10:554/Streaming/Channels/101
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_camera_onvif.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
port=80
flux=""
derive_warn=60
derive_crit=3600
fichier_creds="/etc/centreon/camera_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Caméra (premier argument)
  -p  Port (défaut 80)
  -f  Adresse RTSP à contrôler, sans compte (défaut : celles annoncées par la
      caméra)
  -d  Écart d'horloge en secondes, WARNING (défaut 60)
  -D  Écart d'horloge en secondes, CRITICAL (défaut 3600)
  -C  Fichier d'identifiants (défaut /etc/centreon/camera_credentials.conf)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:f:d:D:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        f) flux="$OPTARG" ;;
        d) derive_warn="$OPTARG" ;;
        D) derive_crit="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port derive_warn derive_crit delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl openssl md5sum timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi

prefixe="Caméra ${hote}"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING. Les CRITICAL passent en tête de la sortie, qui
# n'affiche que les dix premiers problèmes
signaler() {
    local -a gravites=(0 1 3 2)
    (( gravites[$1] > gravites[etat] )) && etat=$1
    if (( $1 == CRITICAL )); then
        problemes=("${problemes[@]:0:critiques_vus}" "$2" "${problemes[@]:critiques_vus}")
        critiques_vus=$((critiques_vus + 1))
    else
        problemes+=("$2")
    fi
}

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
}

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets (emoji) sont retirés : la base Centreon
# en utf8mb3 refuserait la sortie entière
conclure() {
    local -a noms=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

adresse=$hote
[[ "$hote" == *:* ]] && adresse="[${hote}]"
# Entête de sécurité ONVIF : condensat du mot de passe, daté à l'heure de la caméra
# pour qu'une horloge fausse ne fasse pas refuser le compte
entete_securite() {
    [[ -z "${CAMERA_UTILISATEUR:-}" ]] && return
    local alea date_creee condensat utilisateur
    alea=$(openssl rand -hex 16)
    date_creee=$(date -u -d "@$(( $(date +%s) + decalage ))" +%Y-%m-%dT%H:%M:%SZ)
    condensat=$({ printf '%b' "$(sed 's/../\\x&/g' <<< "$alea")"; printf '%s%s' "$date_creee" "${CAMERA_MOT_DE_PASSE:-}"; } | openssl dgst -sha1 -binary | openssl base64)
    utilisateur=$(sed 's/&/\&amp;/g; s/</\&lt;/g' <<< "$CAMERA_UTILISATEUR")
    printf '<s:Header><Security s:mustUnderstand="1" xmlns="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-secext-1.0.xsd"><UsernameToken><Username>%s</Username><Password Type="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-username-token-profile-1.0#PasswordDigest">%s</Password><Nonce EncodingType="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-soap-message-security-1.0#Base64Binary">%s</Nonce><Created xmlns="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-utility-1.0.xsd">%s</Created></UsernameToken></Security></s:Header>' \
        "$utilisateur" "$condensat" "$(printf '%b' "$(sed 's/../\\x&/g' <<< "$alea")" | openssl base64)" "$date_creee"
}
# Appelle le service ONVIF d'adresse $2 et range la réponse, sans préfixes
# d'espace de noms, dans la variable nommée $1 ; rend 1 si la caméra refuse
demander() {
    local texte_lu code_lu
    texte_lu=$(curl -s -S --max-time "$delai" -w '\n%{http_code}' -H 'Content-Type: application/soap+xml; charset=utf-8' --data @- "$2" 2>&1 \
        <<< "<?xml version=\"1.0\" encoding=\"UTF-8\"?><s:Envelope xmlns:s=\"http://www.w3.org/2003/05/soap-envelope\">$4<s:Body>$3</s:Body></s:Envelope>") || {
        echo "CRITICAL - ${prefixe} : injoignable ($(grep -m1 '^curl: (' <<< "$texte_lu" | sed 's/^curl: ([0-9]*) //' | cut -c1-120))"; exit $CRITICAL; }
    code_lu=${texte_lu##*$'\n'}
    texte_lu=$(tr -d '\r\n' <<< "${texte_lu%$'\n'*}" | sed -E 's/<(\/?)[A-Za-z0-9_-]+:/<\1/g')
    printf -v "$1" '%s' "$texte_lu"
    [[ "$code_lu" == "200" && "$texte_lu" != *"<Fault>"* ]]
}
balise() { sed -nE "s/.*<$2[^>]*>([^<]*)<\/$2>.*/\1/p" <<< "$1" | head -1; }

decalage=0; texte=""; adresses=()
[[ -n "$flux" ]] && adresses=("$flux")
service="http://${adresse}:${port}/onvif/device_service"
if [[ -z "$flux" ]]; then
    demander horloge "$service" '<GetSystemDateAndTime xmlns="http://www.onvif.org/ver10/device/wsdl"/>' ""
    utc=$(sed -nE 's/.*<UTCDateTime>(.*)<\/UTCDateTime>.*/\1/p' <<< "$horloge")
    [[ -z "$utc" && "$horloge" != *"<Envelope"* ]] && { echo "UNKNOWN - ${prefixe} : pas de service ONVIF sur le port ${port}"; exit $UNKNOWN; }
    if [[ -n "$utc" ]]; then
        printf -v instant '%04d-%02d-%02d %02d:%02d:%02d' "$((10#$(balise "$utc" Year)))" "$((10#$(balise "$utc" Month)))" "$((10#$(balise "$utc" Day)))" "$((10#$(balise "$utc" Hour)))" "$((10#$(balise "$utc" Minute)))" "$((10#$(balise "$utc" Second)))"
        decalage=$(( $(date -u -d "$instant" +%s) - $(date +%s) ))
        comparer "${decalage#-}" "$derive_warn" "$derive_crit" "horloge décalée de $(duree "${decalage#-}")"
        mesure decalage_horloge "${decalage#-}" s "$derive_warn" "$derive_crit"
        texte=", horloge à ${decalage#-} s près"
    else signaler $WARNING "horloge non communiquée"; fi
    if [[ -n "${CAMERA_UTILISATEUR:-}" ]]; then
        if ! demander capacites "$service" '<GetCapabilities xmlns="http://www.onvif.org/ver10/device/wsdl"><Category>Media</Category></GetCapabilities>' "$(entete_securite)"; then
            echo "UNKNOWN - ${prefixe} : compte ONVIF refusé ($(balise "$capacites" Text | cut -c1-100))"
            exit $UNKNOWN
        fi
        media=$(sed -nE 's/.*<Media>.*<XAddr>([^<]*)<\/XAddr>.*/\1/p' <<< "$capacites")
        # Derrière une redirection de port, l'adresse annoncée n'est pas joignable
        media="http://${adresse}:${port}/${media#*://*/}"
        demander profils "$media" '<GetProfiles xmlns="http://www.onvif.org/ver10/media/wsdl"/>' "$(entete_securite)" || { echo "UNKNOWN - ${prefixe} : profils vidéo refusés à ce compte"; exit $UNKNOWN; }
        while IFS= read -r profil; do
            [[ -z "$profil" ]] && continue
            demander adresse_flux "$media" "<GetStreamUri xmlns=\"http://www.onvif.org/ver10/media/wsdl\"><StreamSetup><Stream xmlns=\"http://www.onvif.org/ver10/schema\">RTP-Unicast</Stream><Transport xmlns=\"http://www.onvif.org/ver10/schema\"><Protocol>RTSP</Protocol></Transport></StreamSetup><ProfileToken>${profil}</ProfileToken></GetStreamUri>" "$(entete_securite)" || continue
            adresses+=("$(balise "$adresse_flux" Uri | sed 's/&amp;/\&/g')")
        done < <(grep -oE '<Profiles [^>]*token="[^"]*"' <<< "$profils" | sed 's/.*token="//; s/"$//')
        (( ${#adresses[@]} == 0 )) && signaler $CRITICAL "aucun flux annoncé"
    fi
fi

condense() { printf '%s' "$1" | md5sum | cut -d' ' -f1; }
# Envoie une demande DESCRIBE sur la connexion ouverte (descripteur 3) et range
# la réponse, entêtes et description, dans « reponse », son code dans « code_flux »
decrire() {
    local ligne longueur=0 corps_lu=""
    printf 'DESCRIBE %s RTSP/1.0\r\nCSeq: %s\r\nUser-Agent: supervision\r\nAccept: application/sdp\r\n%s\r\n' "$1" "$2" "${3:+Authorization: $3$'\r\n'}" >&3
    reponse=""
    while IFS= read -r -t "${delai%.*}" ligne <&3; do
        ligne=${ligne%$'\r'}
        [[ -z "$ligne" ]] && break
        reponse+="${ligne}"$'\n'
        [[ "${ligne,,}" =~ ^content-length:\ *([0-9]+) ]] && longueur=${BASH_REMATCH[1]}
    done
    (( longueur > 0 )) && IFS= LC_ALL=C read -r -t "${delai%.*}" -N "$longueur" corps_lu <&3
    code_flux=""
    [[ "$reponse" =~ ^RTSP/[0-9.]+\ ([0-9]{3}) ]] && code_flux=${BASH_REMATCH[1]}
    reponse+=$corps_lu
}
servis=0; codecs=""
for adresse_vue in "${adresses[@]}"; do
    court=${adresse_vue#rtsp://}; serveur=${court%%/*}; court="/${court#*/}"
    [[ "$adresse_vue" == rtsp://* ]] || { signaler $UNKNOWN "flux ${adresse_vue} : adresse RTSP attendue"; continue; }
    port_flux=554
    [[ "$serveur" =~ :([0-9]+)$ ]] && { port_flux=${BASH_REMATCH[1]}; serveur=${serveur%:*}; }
    serveur=${serveur#[}; serveur=${serveur%]}
    # Essai préalable sous délai : l'ouverture d'une prise par bash n'en a pas
    # shellcheck disable=SC2016 # développé par le bash lancé, pas ici
    if ! timeout "$delai" bash -c ': < "/dev/tcp/$1/$2"' _ "$serveur" "$port_flux" 2>/dev/null || ! { exec 3<>"/dev/tcp/${serveur}/${port_flux}"; } 2>/dev/null; then
        signaler $CRITICAL "flux ${court} : aucune réponse du port RTSP ${port_flux}"
        continue
    fi
    decrire "$adresse_vue" 1
    if [[ "$code_flux" == "401" && -n "${CAMERA_UTILISATEUR:-}" ]]; then
        defi=$(grep -im1 '^WWW-Authenticate: *Digest' <<< "$reponse")
        if [[ -n "$defi" ]]; then
            domaine=$(sed -nE 's/.*realm="([^"]*)".*/\1/p' <<< "$defi"); alea=$(sed -nE 's/.*nonce="([^"]*)".*/\1/p' <<< "$defi")
            preuve=$(condense "$(condense "${CAMERA_UTILISATEUR}:${domaine}:${CAMERA_MOT_DE_PASSE:-}"):${alea}:$(condense "DESCRIBE:${adresse_vue}")")
            decrire "$adresse_vue" 2 "Digest username=\"${CAMERA_UTILISATEUR}\", realm=\"${domaine}\", nonce=\"${alea}\", uri=\"${adresse_vue}\", response=\"${preuve}\""
        else decrire "$adresse_vue" 2 "Basic $(printf '%s:%s' "$CAMERA_UTILISATEUR" "${CAMERA_MOT_DE_PASSE:-}" | openssl base64 -A)"; fi
    fi
    exec 3>&-
    if [[ "$code_flux" == "200" && "$reponse" == *"m=video"* ]]; then
        servis=$((servis + 1))
        codecs+=", $(sed -nE 's/^a=rtpmap:[0-9]+ (H26[45]|JPEG|MP4V-ES|AV1).*/\1/p' <<< "$reponse" | head -1)"
    elif [[ "$code_flux" == "200" ]]; then signaler $CRITICAL "flux ${court} sans piste vidéo"
    elif [[ "$code_flux" == "401" || "$code_flux" == "403" ]]; then signaler $UNKNOWN "flux ${court} : compte $([[ -n "${CAMERA_UTILISATEUR:-}" ]] && echo "refusé" || echo "exigé")"
    elif [[ -z "$code_flux" ]]; then signaler $CRITICAL "flux ${court} : connexion acceptée mais aucune réponse RTSP"
    else signaler $CRITICAL "flux ${court} non servi (RTSP ${code_flux})"; fi
done
if (( ${#adresses[@]} > 0 )); then
    mesure flux_servis "$servis"
    texte=", ${servis} flux vidéo servi(s)$([[ -n "${codecs//, /}" ]] && echo " (${codecs#, })")${texte}"
else texte+=", flux non contrôlé (compte absent)"; fi
conclure "${texte#, }"
