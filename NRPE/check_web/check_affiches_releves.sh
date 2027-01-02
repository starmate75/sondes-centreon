#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_affiches_releves.sh
# Description : Fraîcheur des relevés que le NAS pousse vers exemple.fr,
#               lue sur sante.php du site : relevé des arrivages (horaire, à HH:05
#               dans une plage d'heures) et relevé de la file des étiquettes DYMO
#               (chaque minute). Le retard se mesure au dernier créneau prévu, pas
#               à l'âge brut. WARNING aussi si une étiquette attend depuis trop
#               longtemps (DYMO éteinte, rouleau vide). Les relevés tournent dans
#               le conteneur affiches-taches du NAS, toujours allumé. Relevé horaire
#               suspendu depuis le site : son retard n'est pas compté, et repart de
#               zéro à la reprise.
# Version     : 1.2
# Usage       : ./check_affiches_releves.sh [-U <url>] [-P <h1-h2>] [-M <minute>]
#                 [-w <min>] [-c <min>] [-W <min>] [-C <min>] [-F <min>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Seuils par défaut (arrivages 90/180 min de retard, étiquettes 10/30 min,
#   étiquette en attente depuis 120 min) :
#   ./check_affiches_releves.sh
#
#   --- Intégration Centreon (NRPE sur poste-admin) ---
#   nrpe.cfg : command[check_affiches_releves]=/usr/lib/nagios/plugins/check_affiches_releves.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_affiches_releves
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Le relevé horaire part jusqu'à 3 min après le créneau (RandomizedDelaySec) et dure
# quelques minutes : un créneau ne compte qu'une fois cette marge écoulée
readonly MARGE_ARRIVAGES=1200
readonly MARGE_ETIQUETTES=180

url="https://exemple.fr/sante.php"
plage="7-23"
minute=5
seuil_warning=90
seuil_critical=180
seuil_warning_etiq=10
seuil_critical_etiq=30
seuil_file=120

while getopts "U:P:M:w:c:W:C:F:h" opt; do
    case $opt in
        U) url="$OPTARG" ;;
        P) plage="$OPTARG" ;;
        M) minute="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        W) seuil_warning_etiq="$OPTARG" ;;
        C) seuil_critical_etiq="$OPTARG" ;;
        F) seuil_file="$OPTARG" ;;
        h) echo "Usage: $(basename "$0") [-U <url>] [-P <h1-h2>] [-M <minute>] [-w <min>] [-c <min>] [-W <min>] [-C <min>] [-F <min>]"; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$plage" =~ ^([0-9]{1,2})-([0-9]{1,2})$ ]] || { echo "UNKNOWN - Plage d'heures invalide (-P h1-h2)"; exit $UNKNOWN; }
heure_debut=$((10#${BASH_REMATCH[1]}))
heure_fin=$((10#${BASH_REMATCH[2]}))
for v in "$minute" "$seuil_warning" "$seuil_critical" "$seuil_warning_etiq" "$seuil_critical_etiq" "$seuil_file"; do
    [[ "$v" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Valeur numérique attendue : ${v}"; exit $UNKNOWN; }
done
command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq absent"; exit $UNKNOWN; }

etat=$(curl -fsS --max-time 20 "$url" 2>/dev/null) || { echo "UNKNOWN - ${url} injoignable"; exit $UNKNOWN; }
arrivages=$(jq -r '.arrivages // empty' <<< "$etat" 2>/dev/null)
etiquettes=$(jq -r '.etiquettes // empty' <<< "$etat" 2>/dev/null)
file=$(jq -r '.file // 0' <<< "$etat" 2>/dev/null)
file_ancienne=$(jq -r '.file_plus_ancienne // empty' <<< "$etat" 2>/dev/null)
# « // » de jq prendrait false pour une valeur absente
suivi=$(jq -r '.suivi' <<< "$etat" 2>/dev/null)
suivi_depuis=$(jq -r '.suivi_depuis // empty' <<< "$etat" 2>/dev/null)
[[ "$file" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Réponse illisible de ${url}"; exit $UNKNOWN; }

maintenant=$(date +%s)
demarrage=$(( maintenant - $(cut -d. -f1 /proc/uptime) ))

# Dernier créneau du minuteur horaire (HH:minute dans la plage) écoulé depuis la marge
dernier_creneau() {
    local limite=$(( maintenant - MARGE_ARRIVAGES )) t h i
    t=$(date -d "$(date -d "@$limite" '+%F %H'):$(printf '%02d' "$minute")" +%s) || return 1
    (( t > limite )) && t=$(( t - 3600 ))
    for (( i = 0; i < 25; i++ )); do
        h=$((10#$(date -d "@$t" +%H)))
        (( h >= heure_debut && h <= heure_fin )) && { echo "$t"; return 0; }
        t=$(( t - 3600 ))
    done
    return 1
}

# Retard des arrivages : écart entre le dernier créneau dû et le dernier relevé. Juste après
# le démarrage, le rattrapage (Persistent=) n'a pas encore eu le temps de passer.
retard_arrivages=0
if [[ "$suivi" != "false" ]] && (( maintenant - demarrage >= MARGE_ARRIVAGES )); then
    creneau=$(dernier_creneau) || { echo "UNKNOWN - Créneau du relevé incalculable"; exit $UNKNOWN; }
    genere=$(date -d "$arrivages" +%s 2>/dev/null) || genere=0
    # Suivi réactivé depuis le dernier relevé : le retard se compte à partir de la reprise
    reprise=$(date -d "${suivi_depuis:-@0}" +%s 2>/dev/null) || reprise=0
    (( reprise > genere )) && genere=$reprise
    (( genere < creneau )) && retard_arrivages=$(( (creneau - genere) / 60 ))
fi

retard_etiquettes=0
if (( maintenant - demarrage >= MARGE_ETIQUETTES )); then
    releve=$(date -d "$etiquettes" +%s 2>/dev/null) || releve=0
    (( releve < maintenant - MARGE_ETIQUETTES )) && retard_etiquettes=$(( (maintenant - releve) / 60 ))
fi

attente_file=0
if [[ -n "$file_ancienne" ]]; then
    ancienne=$(date -d "$file_ancienne" +%s 2>/dev/null) && attente_file=$(( (maintenant - ancienne) / 60 ))
fi

perf="'retard_arrivages'=${retard_arrivages}min;${seuil_warning};${seuil_critical};0 'retard_etiquettes'=${retard_etiquettes}min;${seuil_warning_etiq};${seuil_critical_etiq};0 'file_etiquettes'=${file};;;0 'attente_file'=${attente_file}min;${seuil_file};;0"
code=$OK
messages=()

if (( retard_arrivages >= seuil_critical )); then
    code=$CRITICAL; messages+=("relevé des arrivages en retard de ${retard_arrivages} min")
elif (( retard_arrivages >= seuil_warning )); then
    code=$WARNING; messages+=("relevé des arrivages en retard de ${retard_arrivages} min")
fi
if (( retard_etiquettes >= seuil_critical_etiq )); then
    code=$CRITICAL; messages+=("file des étiquettes non relevée depuis ${retard_etiquettes} min")
elif (( retard_etiquettes >= seuil_warning_etiq )); then
    (( code < WARNING )) && code=$WARNING; messages+=("file des étiquettes non relevée depuis ${retard_etiquettes} min")
fi
if (( file > 0 && attente_file >= seuil_file )); then
    (( code < WARNING )) && code=$WARNING; messages+=("${file} étiquette(s) en attente depuis ${attente_file} min (DYMO ?)")
fi

texte_arrivages="arrivages $(date -d "$arrivages" '+%H:%M' 2>/dev/null)"
[[ "$suivi" == "false" ]] && texte_arrivages="arrivages suspendus depuis le $(date -d "${suivi_depuis:-now}" '+%d/%m' 2>/dev/null)"

case $code in
    "$OK") echo "OK - Relevés à jour (${texte_arrivages}, étiquettes $(date -d "$etiquettes" '+%H:%M' 2>/dev/null), ${file} en file) | ${perf}" ;;
    "$WARNING") echo "WARNING - $(IFS=';'; echo "${messages[*]}" | sed 's|;| / |g') | ${perf}" ;;
    *) echo "CRITICAL - $(IFS=';'; echo "${messages[*]}" | sed 's|;| / |g') | ${perf}" ;;
esac
exit $code
