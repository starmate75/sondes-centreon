#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_passages_idfm.sh
# Description : Prochains passages d'une ligne d'Île-de-France à une gare, par
#               destination, d'après l'API « Prochains passages – requête
#               unitaire » de PRIM (Île-de-France Mobilités, clé gratuite).
#               RER, Transilien : heure théorique et heure réelle, d'où le
#               retard ; un retard d'au moins -w (-c) minutes ou un train
#               supprimé → WARNING (CRITICAL). Métro : pas d'horaire
#               théorique, seulement l'heure réelle ; -A alerte si le
#               prochain métro est à plus de -A minutes (défaut : aucun).
#               Une seule requête par zone d'arrêt, toutes lignes confondues,
#               mise en cache -C secondes et partagée par les services des
#               lignes de cette zone : le quota PRIM est de 1 000 requêtes
#               par jour pour cette API (remis à zéro à 02h). Avec 4 zones
#               et -C 420 : environ 820 requêtes par jour. Si PRIM refuse
#               (quota épuisé), le cache de moins de 30 min sert encore.
#               Cache : /var/tmp/prim_passages_<zone>.json
# Date        : 2026-12-23
# Version     : 1.4
# Usage       : ./check_passages_idfm.sh -z <id_zone_arret> -l <id_ligne> [-n <nb>] [-w <min>] [-c <min>] [-A <min>] [-C <s>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Ligne N à Paris-Montparnasse :
#   ./check_passages_idfm.sh -z 43238 -l C01736
#
#   Métro 1 à Champs-Élysées – Clemenceau, alerte si plus de 8 min d'attente :
#   ./check_passages_idfm.sh -z 42531 -l C01371 -A 8
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_passages_idfm.sh -z "$_SERVICEGARE$" -l "$_SERVICELIGNE$" -n "$_SERVICENOMBRE$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$" -A "$_SERVICEATTENTE$"
#   (macros du service, un champ vide = valeur par défaut)
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly CREDS_FILE="/etc/centreon/prim_credentials.conf"
readonly API="https://prim.iledefrance-mobilites.fr/marketplace/stop-monitoring"
readonly AGE_SECOURS=1800

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    echo "Usage : $(basename "$0") -z <id_zone_arret> -l <id_ligne> [-n <nb>] [-w <min>] [-c <min>] [-A <min>] [-C <s>] [-t <timeout>]"
    echo ""
    echo "  -z  Identifiant IDFM de la zone d'arrêt (jeu « zones-d-arrets », ex. 43238 gare Montparnasse) (obligatoire)"
    echo "  -l  Identifiant IDFM de la ligne, ex. C01736 (ligne N) (obligatoire)"
    echo "  -n  Passages affichés par destination (défaut: 3)"
    echo "  -w  Retard WARNING en minutes, RER et trains (défaut: 5)"
    echo "  -c  Retard CRITICAL en minutes, RER et trains (défaut: 15)"
    echo "  -A  Attente du prochain passage déclenchant WARNING, en minutes (défaut: aucune)"
    echo "  -C  Durée du cache partagé de la zone, en secondes (défaut: 420)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 30)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

zone=""
ligne=""
nombre=3
seuil_warning=5
seuil_critical=15
attente_max=""
duree_cache=420
timeout=30

while getopts "z:l:n:w:c:A:C:t:h" opt; do
    case $opt in
        z) zone="$OPTARG" ;;
        l) ligne="${OPTARG#line:IDFM:}" ;;
        n) nombre="${OPTARG:-$nombre}" ;;
        w) seuil_warning="${OPTARG:-$seuil_warning}" ;;
        c) seuil_critical="${OPTARG:-$seuil_critical}" ;;
        A) attente_max="$OPTARG" ;;
        C) duree_cache="${OPTARG:-$duree_cache}" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$zone" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Zone d'arrêt manquante ou invalide (-z)"; exit $UNKNOWN; }
[[ "$ligne" =~ ^C[0-9]{5}$ ]] || { echo "UNKNOWN - Identifiant de ligne manquant ou invalide (-l, ex. C01736)"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }
[[ -r "$CREDS_FILE" ]] || { echo "UNKNOWN - Fichier de clé PRIM illisible : ${CREDS_FILE}"; exit $UNKNOWN; }
source "$CREDS_FILE"
[[ -z "${PRIM_CLE:-}" ]] && { echo "UNKNOWN - Variable PRIM_CLE absente de ${CREDS_FILE}"; exit $UNKNOWN; }

# Cache de la zone : les services des autres lignes de la même zone le réutilisent
cache="/var/tmp/prim_passages_${zone}.json"
age() { [[ -s "$cache" ]] && echo $(( $(date +%s) - $(stat -c %Y "$cache") )) || echo 999999; }
exec 9>"${cache}.lock"
flock -w 20 9 || { echo "UNKNOWN - Verrou du cache PRIM de la zone ${zone} non obtenu en 20 s"; exit $UNKNOWN; }
note=""
if (( $(age) > duree_cache )); then
    reponse=$(curl -s --max-time "$timeout" --config <(option_curl header "apikey: ${PRIM_CLE}") "${API}?MonitoringRef=STIF:StopArea:SP:${zone}:" 2>/dev/null)
    if jq -e '.Siri.ServiceDelivery.StopMonitoringDelivery' <<< "$reponse" &>/dev/null; then
        printf '%s' "$reponse" > "${cache}.$$" && mv -f "${cache}.$$" "$cache"
    elif (( $(age) <= AGE_SECOURS )); then
        note=" (PRIM : $(jq -r '.message // .fault.faultstring // "réponse invalide"' <<< "$reponse" 2>/dev/null | head -c 60), données de $(date -d "@$(stat -c %Y "$cache")" +%Hh%M))"
    else
        flock -u 9
        echo "UNKNOWN - Réponse PRIM inattendue : $(jq -r '.message // .fault.faultstring // "JSON invalide ou API injoignable"' <<< "$reponse" 2>/dev/null | head -c 120)"
        exit $UNKNOWN
    fi
fi
flock -u 9
json=$(cat "$cache")

# Un passage par ligne : destination<US>gare<US>heure_réelle<US>retard_s<US>statut
# (heure de départ, sinon d'arrivée au terminus ; retard vide sans horaire
# théorique). TZ=UTC : jq 1.6 décale fromdateiso8601 d'une heure en été.
passages=$(TZ=UTC jq -r --arg l "STIF:Line::${ligne}:" '
    def ts: if . == null then null else sub("\\.[0-9]+"; "") | fromdateiso8601 end;
    .Siri.ServiceDelivery.StopMonitoringDelivery[0] as $d
    | ($d.MonitoredStopVisit // [])[] | .MonitoredVehicleJourney
    | select(.LineRef.value == $l)
    | .MonitoredCall as $m
    | (($m.ExpectedDepartureTime // $m.ExpectedArrivalTime // $m.AimedDepartureTime // $m.AimedArrivalTime) | ts) as $reel
    | (($m.AimedDepartureTime // $m.AimedArrivalTime) | ts) as $prevu
    | select($reel != null)
    | [(.DestinationName[0].value // "?"), ($m.StopPointName[0].value // ""), $reel,
       (if $prevu != null then $reel - $prevu else "" end),
       ($m.DepartureStatus // $m.ArrivalStatus // "")]
    | map(tostring) | join("\u001f")
' <<< "$json" 2>/dev/null | sort -t$'\x1f' -k3,3n)

gare=$(jq -r '[.Siri.ServiceDelivery.StopMonitoringDelivery[0].MonitoredStopVisit[]?.MonitoredVehicleJourney.MonitoredCall.StopPointName[0].value] | first // empty' <<< "$json" 2>/dev/null)
# Nom de l'arrêt de la ligne elle-même (une zone regroupe plusieurs arrêts : « Montparnasse », « Paris Montparnasse »)
gare_ligne=$(head -1 <<< "$passages" | cut -d$'\x1f' -f2)
[[ -n "$gare_ligne" ]] && gare=$gare_ligne
[[ -z "$gare" ]] && gare="zone ${zone}"

if [[ -z "$passages" ]]; then
    echo "OK - Aucun passage annoncé de la ligne ${ligne} à ${gare} (hors service ou fin de journée) | 'attente'=0min;;;0 'retard_max'=0min;${seuil_warning};${seuil_critical};0"
    exit $OK
fi

maintenant=$(date +%s)
etat=$OK
retard_max=0
attente=""
declare -A liste=() vus=()
ordre=()
while IFS=$'\x1f' read -r destination _ reel retard statut; do
    [[ -z "$reel" ]] && continue
    (( reel < maintenant - 60 )) && continue
    [[ -z "${vus[$destination]+x}" ]] && { vus[$destination]=0; ordre+=("$destination"); }
    (( vus[$destination] >= nombre )) && continue
    (( vus[$destination]++ ))
    [[ -z "$attente" ]] && attente=$(( (reel - maintenant) / 60 ))
    (( attente < 0 )) && attente=0
    texte=$(date -d "@${reel}" +%Hh%M)
    case $statut in
        cancelled|missed|noReport)
            [[ "$statut" == "cancelled" ]] && { texte+=" SUPPRIMÉ"; (( etat < WARNING )) && etat=$WARNING; } ;;
    esac
    if [[ -n "$retard" ]]; then
        minutes=$(( retard / 60 ))
        (( minutes > retard_max )) && retard_max=$minutes
        (( minutes >= 1 )) && texte+=" (+${minutes} min)"
        if (( minutes >= seuil_critical )); then etat=$CRITICAL
        elif (( minutes >= seuil_warning && etat < WARNING )); then etat=$WARNING; fi
    fi
    liste[$destination]+="${liste[$destination]:+, }${texte}"
done <<< "$passages"

if [[ -n "$attente_max" && -n "$attente" ]] && (( attente >= attente_max && etat < WARNING )); then
    etat=$WARNING
fi

details=()
for destination in "${ordre[@]}"; do
    [[ -n "${liste[$destination]:-}" ]] && details+=("→ ${destination} : ${liste[$destination]}")
done
sortie=$(printf '%s / ' "${details[@]}")

case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
echo "${l} - ${gare} : ${sortie% / } — prochain dans ${attente:-?} min${note} | 'attente'=${attente:-0}min;${attente_max};;0 'retard_max'=${retard_max}min;${seuil_warning};${seuil_critical};0"
exit "$etat"
