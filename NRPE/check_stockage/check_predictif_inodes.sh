#!/bin/bash
# =============================================
# check_predictif_inodes - Prédiction de saturation des inodes
# Nom     : "check_predictif_inodes.sh"
# Version : 1.2
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# =============================================
#sudo mkdir -p /var/cache/centreon
#sudo chown -R centreon-engine:centreon-engine /var/cache/centreon
#sudo chmod -R 750 /var/cache/centreon
# =============================================
# EXEMPLES D'UTILISATION :
#
#   Prédiction sur la partition / :
#   ./check_predictif_inodes.sh -p /
#
#   Avec seuils, fenêtre d'alerte et maturation personnalisés :
#   ./check_predictif_inodes.sh -p /var -w 80 -c 90 -d 30 -h 60 -m 21
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_predictif_inodes.sh -p $_SERVICEPATH$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_predictif_inodes]=/usr/lib/nagios/plugins/check_predictif_inodes.sh -p $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_predictif_inodes -a $_SERVICEPATH$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_predictif_inodes.sh : /usr/lib/nagios/plugins/check_predictif_inodes.sh -p $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_predictif_inodes!$_SERVICEPATH$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================
#======================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
seuil_warning=80
seuil_critical=90
jours_alerte=30
jours_historique=60
jours_maturation=21
repertoire_cache="/var/cache/centreon"
fichier_cache=""

# Formate un taux en inodes/jour vers l'unite lisible la plus adaptee (inodes, k ou M par jour, signe conserve)
formater_taux() {
    local inodes_jour=$1
    local abs=${inodes_jour#-}
    if   (( abs >= 1000000 )); then awk -v v="$inodes_jour" 'BEGIN{printf "%+.2f M inodes/j", v/1000000}'
    elif (( abs >= 1000    )); then awk -v v="$inodes_jour" 'BEGIN{printf "%+.1f k inodes/j", v/1000}'
    else                            printf "%+d inodes/j" "$inodes_jour"
    fi
}

while getopts ":p:w:c:d:h:m:f:" opt; do
    case $opt in
        p) chemin_surveille="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        d) jours_alerte="$OPTARG" ;;
        h) jours_historique="$OPTARG" ;;
        m) jours_maturation="$OPTARG" ;;
        f) fichier_cache="$OPTARG" ;;
        *) echo "Usage: $0 -p <chemin> [-w %] [-c %] [-d jours] [-h jours_histo] [-m jours_maturation] [-f fichier_cache]"; exit $UNKNOWN ;;
    esac
done

[[ -z "$chemin_surveille" ]] && { echo "CRITICAL - Chemin obligatoire (-p)"; exit $CRITICAL; }
[[ ! -d "$chemin_surveille" ]] && { echo "CRITICAL - Chemin $chemin_surveille introuvable"; exit $CRITICAL; }

# Fichier de cache : -f prioritaire, sinon nom dérivé du chemin surveillé
[[ -z "$fichier_cache" ]] && fichier_cache="${repertoire_cache}/predictif_inodes_$(echo "$chemin_surveille" | tr '/ ' '_').dat"
mkdir -p "$(dirname "$fichier_cache")"
date_actuelle=$(date +%s)

# Récupération inodes
inodes_utilises=$(df -iP "$chemin_surveille" | awk 'NR==2 {print $3}')
inodes_total=$(df -iP "$chemin_surveille" | awk 'NR==2 {print $2}')

[[ -z "$inodes_utilises" || -z "$inodes_total" ]] && { echo "CRITICAL - Impossible de lire les inodes"; exit $CRITICAL; }
# Certains systèmes de fichiers (btrfs, vfat...) n'exposent pas de compteur d'inodes
[[ "$inodes_total" -eq 0 ]] && { echo "UNKNOWN - Pas de compteur d'inodes sur ${chemin_surveille} (système de fichiers sans limite d'inodes ?)"; exit $UNKNOWN; }

# Mise à jour cache
echo "$date_actuelle|$inodes_utilises" >> "$fichier_cache"

# Nettoyage historique
awk -v limit=$((date_actuelle - jours_historique*86400)) '$1 >= limit' "$fichier_cache" > "${fichier_cache}.tmp" && mv "${fichier_cache}.tmp" "$fichier_cache"

nb_mesures=$(wc -l < "$fichier_cache")

if [[ $nb_mesures -lt 5 ]]; then
    echo "UNKNOWN - Données insuffisantes ($nb_mesures/5 mesures) | 'inodes_utilises'=${inodes_utilises}"
    exit $UNKNOWN
fi

# Durée d'historique réellement couverte (du plus ancien point au plus récent)
plus_ancien=$(head -1 "$fichier_cache" | cut -d'|' -f1)
jours_couverts=$(( (date_actuelle - plus_ancien) / 86400 ))

# === Régression linéaire ===
# Les x sont centrés sur le premier timestamp : pente identique, mais calcul
# numériquement stable (les timestamps bruts au carré dépassent la précision d'awk)
read -r pente ordonnee < <(awk -F'|' '
    BEGIN { n=0; sumx=0; sumy=0; sumxy=0; sumx2=0 }
    NR==1 { x0=$1 }
    { n++; x=$1-x0; y=$2; sumx+=x; sumy+=y; sumxy+=x*y; sumx2+=x*x }
    END {
        den = n*sumx2 - sumx*sumx;
        if (n<3 || den<=0) { print 0, 0; exit }
        slope = (n*sumxy - sumx*sumy) / den;
        intercept = (sumy - slope*sumx)/n;
        printf "%.4f %.4f", slope, intercept;
    }
' "$fichier_cache")

# Protection contre valeur vide ou erreur
if [[ -z "$pente" || "$pente" == "0" ]]; then
    croissance_jour=0
else
    croissance_jour=$(awk "BEGIN {print int($pente * 86400 + 0.5)}" 2>/dev/null || echo 0)
fi

# Seuils en valeur absolue : évite les arrondis d'une comparaison en pourcentage entier
seuil_warning_abs=$(( inodes_total * seuil_warning / 100 ))
seuil_critical_abs=$(( inodes_total * seuil_critical / 100 ))
pourcentage_utilise=$(( inodes_utilises * 100 / inodes_total ))

# Calcul jours restants
if [[ $croissance_jour -le 0 ]]; then
    jours_avant_warning=999
    jours_avant_critical=999
else
    jours_avant_warning=$(( (seuil_warning_abs - inodes_utilises) / croissance_jour ))
    jours_avant_critical=$(( (seuil_critical_abs - inodes_utilises) / croissance_jour ))
    (( jours_avant_warning < 0 ))  && jours_avant_warning=0
    (( jours_avant_critical < 0 )) && jours_avant_critical=0
fi

taux_lisible=$(formater_taux "$croissance_jour")

# Statut
# Un seuil déjà franchi est un constat, pas une prédiction : il prime sur la maturation du cache
if (( inodes_utilises >= seuil_critical_abs )); then
    statut="CRITICAL"
    message="Seuil critique ${seuil_critical}% déjà franchi (${pourcentage_utilise}% utilisé, ${taux_lisible}) sur ${chemin_surveille}"
elif (( inodes_utilises >= seuil_warning_abs )); then
    statut="WARNING"
    message="Seuil warning ${seuil_warning}% déjà franchi (${pourcentage_utilise}% utilisé, ${taux_lisible}) sur ${chemin_surveille}"
elif (( jours_couverts < jours_maturation )); then
    # Cache pas encore assez mûr : on remonte le taux provisoire mais on n'alerte jamais
    statut="OK"
    message="Maturation en cours (${jours_couverts}/${jours_maturation} j d'historique) - prédiction différée, taux provisoire ${taux_lisible} (${chemin_surveille})"
elif [[ $croissance_jour -lt 0 ]]; then
    statut="OK"
    message="Décroissance ${taux_lisible} sur ${chemin_surveille} (${pourcentage_utilise}% utilisé)"
elif [[ $croissance_jour -eq 0 ]]; then
    statut="OK"
    message="Pas de croissance détectée (${taux_lisible}) sur ${chemin_surveille}"
elif [[ $jours_avant_critical -le $jours_alerte ]]; then
    statut="CRITICAL"
    message="Inodes saturés dans ${jours_avant_critical} jours (${taux_lisible}) sur ${chemin_surveille}"
elif [[ $jours_avant_warning -le $jours_alerte ]]; then
    statut="WARNING"
    message="Inodes saturés dans ${jours_avant_warning} jours (${taux_lisible}) sur ${chemin_surveille}"
else
    statut="OK"
    message="Croissance normale ${taux_lisible} - critique estimée dans ${jours_avant_critical} jours (${chemin_surveille})"
fi

# Perfdata (noms en français, sans accents)
perfdata="'inodes_utilises'=${inodes_utilises};${seuil_warning_abs};${seuil_critical_abs};0;${inodes_total} "
perfdata+="'inodes_total'=${inodes_total};;;; "
# Pas de minimum sur la croissance : un min=0 ferait stocker NaN pour toute décroissance
perfdata+="'croissance_jour'=${croissance_jour};;;; "
perfdata+="'jours_avant_warning'=${jours_avant_warning}j;;;0 "
perfdata+="'jours_avant_critical'=${jours_avant_critical}j;;;0 "

echo "$statut - $message | $perfdata"

# Sortie propre
case $statut in
    OK)      exit $OK ;;
    WARNING) exit $WARNING ;;
    CRITICAL) exit $CRITICAL ;;
    *)       exit $UNKNOWN ;;
esac
