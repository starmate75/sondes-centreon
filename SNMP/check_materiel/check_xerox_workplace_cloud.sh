#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_xerox_workplace_cloud.sh
# Description : Surveille en SNMP la réception, par un copieur Xerox, de sa
#               configuration depuis Xerox Workplace Cloud (XWC, service de
#               gestion des copieurs wdm.services.xerox.com) : c'est le champ
#               « Configuration file received » du portail Xerox. CRITICAL si
#               l'état n'est pas « Enabled » (« Retry » = le copieur n'arrive
#               plus à joindre le cloud ; constaté en panne, la date restant
#               celle de la dernière réception), WARNING si le serveur n'est
#               pas celui attendu, et fraîcheur de la dernière réception.
#               Ne couvre pas l'authentification par badge ni la libération
#               des impressions, servies par d'autres services Xerox : leur
#               état n'est publié ni en SNMP ni par une API.
#               Le copieur relève sa configuration de lui-même, sans lien
#               avec les impressions : jusqu'à 3 h 30 d'écart en journée,
#               une fois à minuit chaque jour (week-end compris), rien
#               d'autre en veille. La fraîcheur n'est donc contrôlée qu'en
#               heures ouvrées (-o, défaut 09-19, jours -j, défaut lundi-
#               vendredi), et ne compte que les heures ouvrées écoulées
#               depuis la dernière réception : nuits et week-ends exclus,
#               mais une panne de la veille reste en défaut dès l'ouverture.
#               Hors de cette plage le décompte est suspendu : un copieur OK
#               ne peut pas passer en alerte, une alerte en cours est
#               conservée jusqu'à la prochaine réception (pas de faux
#               rétablissement à 19h).
#               OID présent sur AltaLink (C8135, firmware 122.009) ; absent
#               sur VersaLink (C7130) → UNKNOWN.
# Date        : 2026-11-30
# Version     : 1.6
# Usage       : ./check_xerox_workplace_cloud.sh <ip> [-C <communauté>] [-w <heures>] [-c <heures>] [-s <serveur>] [-o <HH-HH>] [-j <J-J>] [-t <timeout>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Par défaut : lundi-vendredi 09h-19h, aucune réception depuis 5 h / 8 h :
#   ./check_xerox_workplace_cloud.sh 10.201.227.17
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_xerox_workplace_cloud.sh $HOSTADDRESS$
#
# =============================================================================

export LC_ALL=C

readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

# « <serveur> : <état> : <Jour>,<Mois> <JJ> <AAAA> <hh:mm:ss> <AM|PM> <fuseau> »
readonly OID_LIAISON=".1.3.6.1.4.1.253.8.74.6.2.1.9.51.4.179.1"
readonly OID_PAGES=".1.3.6.1.2.1.43.10.2.1.4.1.1"
readonly OID_SCANS_RESEAU=".1.3.6.1.4.1.253.8.53.13.2.1.6.11.20.11"
readonly OID_SCANS_EMAIL=".1.3.6.1.4.1.253.8.53.13.2.1.6.11.20.12"

# ── Fonctions ──────────────────────────────────────────────────────────────

# Affiche l'aide.
usage() {
    echo "Usage : $(basename "$0") <ip> [-C <communauté>] [-w <heures>] [-c <heures>] [-s <serveur>] [-o <HH-HH>] [-j <J-J>] [-t <timeout>]"
    echo "  -C  communauté SNMP v2c (défaut : public)"
    echo "  -w  heures sans réception de la configuration, en heures ouvrées, avant WARNING (défaut : 5)"
    echo "  -c  heures sans réception de la configuration, en heures ouvrées, avant CRITICAL (défaut : 8)"
    echo "  -s  serveur cloud attendu (défaut : wdm.services.xerox.com)"
    echo "  -o  heures ouvrées, début-fin (défaut : 09-19)"
    echo "  -j  jours ouvrés, 1=lundi … 7=dimanche (défaut : 1-5)"
    echo "  -t  timeout SNMP en secondes (défaut : 5)"
}

# Somme des secondes ouvrées entre deux instants <debut> <fin> (epoch).
secondes_ouvrees() {
    local debut=$1 fin=$2 total=0 jour j o f
    (( fin <= debut )) && { echo 0; return; }
    jour=$(date -d "$(date -d "@${debut}" +%F)" +%s)
    while (( jour < fin )); do
        j=$(date -d "@${jour}" +%u)
        if (( j >= jour_debut && j <= jour_fin )); then
            o=$(date -d "$(date -d "@${jour}" +%F) ${heure_ouverture}:00" +%s)
            f=$(date -d "$(date -d "@${jour}" +%F) ${heure_fermeture}:00" +%s)
            (( o < debut )) && o=$debut
            (( f > fin )) && f=$fin
            (( f > o )) && (( total += f - o ))
        fi
        jour=$(date -d "$(date -d "@${jour}" +%F) + 1 day" +%s)
    done
    echo "$total"
}

# Formate une durée en secondes : « 2 h 05 » ou « 12 min ».
formater_duree() {
    local s=$1
    (( s < 0 )) && s=0
    if (( s >= 3600 )); then
        printf '%d h %02d' $(( s / 3600 )) $(( s % 3600 / 60 ))
    else
        printf '%d min' $(( s / 60 ))
    fi
}

# ── Paramètres ─────────────────────────────────────────────────────────────

hote=""
communaute="public"
seuil_warning=5
seuil_critical=8
serveur_attendu="wdm.services.xerox.com"
plage_heures="09-19"
plage_jours="1-5"
timeout=5

# L'IP est le premier argument, sans option ; les options suivent.
[[ "${1:-}" == "-h" ]] && { usage; exit $STATE_UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts ":C:w:c:s:o:j:t:h" opt; do
    case $opt in
        C) communaute="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        s) serveur_attendu="$OPTARG" ;;
        o) plage_heures="$OPTARG" ;;
        j) plage_jours="$OPTARG" ;;
        t) timeout="$OPTARG" ;;
        h) usage; exit $STATE_UNKNOWN ;;
        :) echo "UNKNOWN - Valeur manquante pour -${OPTARG}"; exit $STATE_UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG} (l'IP est le premier argument, sans -H)"; exit $STATE_UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse IP du copieur manquante (premier argument)"; exit $STATE_UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'IP doit être le premier argument)"; exit $STATE_UNKNOWN; }
for v in "$seuil_warning" "$seuil_critical" "$timeout"; do
    [[ "$v" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Valeur numérique entière attendue : '$v'"; exit $STATE_UNKNOWN; }
done
[[ "$plage_heures" =~ ^([0-9]{1,2})-([0-9]{1,2})$ ]] && (( 10#${BASH_REMATCH[1]} < 10#${BASH_REMATCH[2]} && 10#${BASH_REMATCH[2]} <= 24 )) \
    || { echo "UNKNOWN - Heures ouvrées invalides (-o HH-HH) : '$plage_heures'"; exit $STATE_UNKNOWN; }
heure_ouverture=$(( 10#${BASH_REMATCH[1]} )); heure_fermeture=$(( 10#${BASH_REMATCH[2]} ))
[[ "$plage_jours" =~ ^([1-7])-([1-7])$ ]] && (( BASH_REMATCH[1] <= BASH_REMATCH[2] )) \
    || { echo "UNKNOWN - Jours ouvrés invalides (-j J-J) : '$plage_jours'"; exit $STATE_UNKNOWN; }
jour_debut=${BASH_REMATCH[1]}; jour_fin=${BASH_REMATCH[2]}
(( seuil_warning <= seuil_critical )) || { echo "UNKNOWN - Le seuil warning (-w) doit être inférieur ou égal au critical (-c)"; exit $STATE_UNKNOWN; }
command -v snmpget >/dev/null 2>&1 || { echo "UNKNOWN - snmpget introuvable (paquet net-snmp-utils)"; exit $STATE_UNKNOWN; }

maintenant=$(date +%s)

# ── Lecture SNMP ───────────────────────────────────────────────────────────

sortie=$(snmpget -v2c -c "$communaute" -On -Oq -t "$timeout" -r 2 "$hote" \
        "$OID_LIAISON" "$OID_PAGES" "$OID_SCANS_RESEAU" "$OID_SCANS_EMAIL" 2>&1)
code=$?
if (( code != 0 )) || [[ -z "$sortie" ]]; then
    echo "UNKNOWN - Pas de réponse SNMP de ${hote} : ${sortie:-aucune sortie}"
    exit $STATE_UNKNOWN
fi

liaison="" pages="" scans_reseau="" scans_email=""
while read -r oid valeur; do
    [[ "$valeur" == No\ Such* ]] && valeur=""
    valeur="${valeur#\"}"; valeur="${valeur%\"}"
    case "$oid" in
        "$OID_LIAISON")      liaison="$valeur" ;;
        "$OID_PAGES")        pages="$valeur" ;;
        "$OID_SCANS_RESEAU") scans_reseau="$valeur" ;;
        "$OID_SCANS_EMAIL")  scans_email="$valeur" ;;
    esac
done <<< "$sortie"

if [[ -z "$liaison" ]]; then
    echo "UNKNOWN - Ce copieur ne publie pas l'état de réception de sa configuration Workplace Cloud en SNMP (OID ${OID_LIAISON} absent, cas des VersaLink)"
    exit $STATE_UNKNOWN
fi

# L'heure contient elle-même des « : » : découpage par expression régulière
if [[ ! "$liaison" =~ ^(.+)\ :\ ([^:]+)\ :\ [A-Za-z]+,(.+)$ ]]; then
    echo "UNKNOWN - Format inattendu de l'état de réception de la configuration : ${liaison}"
    exit $STATE_UNKNOWN
fi
serveur="${BASH_REMATCH[1]}"
etat_liaison="${BASH_REMATCH[2]}"
date_echange="${BASH_REMATCH[3]}"
epoch_echange=$(date -d "$date_echange" +%s 2>/dev/null) \
    || { echo "UNKNOWN - Date de la dernière réception illisible : ${date_echange}"; exit $STATE_UNKNOWN; }

# ── Évaluation ─────────────────────────────────────────────────────────────

anciennete=$(( maintenant - epoch_echange ))
(( anciennete < 0 )) && anciennete=0
# Seules les heures ouvrées comptent : hors plage, le décompte est figé, ce qui
# empêche tout passage OK → alerte sans jamais lever une alerte déjà posée
jour=$(date -d "@${maintenant}" +%u)
heure=$(( 10#$(date -d "@${maintenant}" +%H) ))
ouvert=0
(( jour >= jour_debut && jour <= jour_fin && heure >= heure_ouverture && heure < heure_fermeture )) && ouvert=1
# Au-delà de 31 jours, la réception est de toute façon en défaut : pas de calcul sans fin
debut_calcul=$(( epoch_echange > maintenant - 31 * 86400 ? epoch_echange : maintenant - 31 * 86400 ))
attente=$(secondes_ouvrees "$debut_calcul" "$maintenant")

code_retour=$STATE_OK
problemes=()

if [[ "$etat_liaison" != "Enabled" ]]; then
    case "$etat_liaison" in
        Retry) problemes+=("échec de réception de la configuration Workplace Cloud (Retry) : le copieur n'arrive plus à joindre le cloud") ;;
        *)     problemes+=("réception de la configuration Workplace Cloud à l'état « ${etat_liaison} »") ;;
    esac
    code_retour=$STATE_CRITICAL
fi

# Hors plage, un seuil atteint pile à la fermeture ne doit pas déclencher d'alerte
limite_warning=$(( seuil_warning * 3600 + 1 - ouvert ))
limite_critical=$(( seuil_critical * 3600 + 1 - ouvert ))
if (( attente >= limite_critical )); then
    problemes+=("aucune configuration reçue du cloud depuis $(formater_duree "$attente") dans les horaires de bureaux")
    code_retour=$STATE_CRITICAL
elif (( attente >= limite_warning )); then
    problemes+=("aucune configuration reçue du cloud depuis $(formater_duree "$attente") dans les horaires de bureaux")
    (( code_retour < STATE_WARNING )) && code_retour=$STATE_WARNING
fi

if [[ "$serveur" != "$serveur_attendu" ]]; then
    problemes+=("serveur ${serveur} au lieu de ${serveur_attendu}")
    (( code_retour < STATE_WARNING )) && code_retour=$STATE_WARNING
fi

details="${serveur} : ${etat_liaison} / dernière configuration reçue il y a $(formater_duree "$anciennete") ($(date -d "@${epoch_echange}" '+%d/%m %Hh%M'))"
# Durée déjà donnée en tête de sortie quand c'est elle qui déclenche l'alerte
(( attente < limite_warning )) && details+=" / $(formater_duree "$attente") sans réception dans les horaires de bureaux"
(( ouvert )) || details+=" (décompte suspendu hors horaires de bureaux)"

perfdata="'anciennete_echange'=$(( anciennete / 60 ))min;;;0 'attente_echange'=$(( attente / 60 ))min;$(( seuil_warning * 60 ));$(( seuil_critical * 60 ));0"
[[ "$pages" =~ ^[0-9]+$ ]] && perfdata+=" 'pages'=${pages}c;;;0"
[[ "$scans_reseau" =~ ^[0-9]+$ && "$scans_email" =~ ^[0-9]+$ ]] && perfdata+=" 'numerisations'=$(( scans_reseau + scans_email ))c;;;0"

case $code_retour in
    "$STATE_OK")       echo "OK - Configuration Workplace Cloud reçue / ${details} | ${perfdata}" ;;
    "$STATE_WARNING")  echo "WARNING - $(IFS='/'; echo "${problemes[*]}" | sed 's|/| / |g') / ${details} | ${perfdata}" ;;
    "$STATE_CRITICAL") echo "CRITICAL - $(IFS='/'; echo "${problemes[*]}" | sed 's|/| / |g') / ${details} | ${perfdata}" ;;
esac
exit $code_retour
