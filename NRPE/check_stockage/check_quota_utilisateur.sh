#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_quota_utilisateur.sh
# Description : Surveille les quotas disque des utilisateurs ou des groupes :
#               dépassements de la limite souple, atteinte de la limite dure et
#               période de grâce expirée
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_quota_utilisateur.sh -f <point_montage> [-m <utilisateur|groupe>]
#               [-u <utilisateur>] [-w <warn_%>] [-c <crit_%>] [-E <regex_exclusion>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

point_montage=""
mode="utilisateur"
utilisateur_cible=""
seuil_warning=85
seuil_critical=95
exclusion=""
libelle=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -f <point_montage> [options]

  -f  Système de fichiers concerné (obligatoire)
  -m  Mode : utilisateur (défaut) ou groupe
  -u  Restreindre à cet utilisateur
  -w  Seuil warning en pourcentage de la limite souple (défaut 85)
  -c  Seuil critical en pourcentage de la limite souple (défaut 95)
  -E  Exclure les comptes dont le nom correspond à cette regex
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Nécessite les droits root (repquota) sauf en mode -u sur soi-même.
AIDE
}

while getopts "f:m:u:w:c:E:l:t:h" opt; do
    case $opt in
        f) point_montage="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        u) utilisateur_cible="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$point_montage" ]] && { echo "UNKNOWN - Point de montage manquant (-f)"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Quotas ${point_montage}"

# Contrôle ciblé d'un seul compte : quota suffit et ne demande pas root
if [[ -n "$utilisateur_cible" ]]; then
    command -v quota >/dev/null 2>&1 || { echo "UNKNOWN - quota introuvable (paquet quota)"; exit $UNKNOWN; }
    sortie=$(timeout "$delai" quota -u "$utilisateur_cible" -w 2>&1)
    code=$?
    [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
    if echo "$sortie" | grep -qi 'no user quotas'; then
        echo "UNKNOWN - ${libelle} : aucun quota défini pour ${utilisateur_cible}"
        exit $UNKNOWN
    fi

    ligne=$(echo "$sortie" | awk -v mp="$point_montage" '$1 == mp { print; exit }')
    [[ -z "$ligne" ]] && { echo "UNKNOWN - ${libelle} : ${utilisateur_cible} n'a pas de quota sur ${point_montage}"; exit $UNKNOWN; }

    utilise=$(echo "$ligne" | awk '{ gsub(/\*/,"",$2); print $2 }')
    souple=$(echo "$ligne" | awk '{ print $3 }')
    dure=$(echo "$ligne" | awk '{ print $4 }')
    [[ "${souple:-0}" -eq 0 ]] && { echo "OK - ${libelle} : ${utilisateur_cible} sans limite souple | 'occupation'=0%;${seuil_warning};${seuil_critical};0;100"; exit $OK; }

    taux=$(awk -v u="$utilise" -v s="$souple" 'BEGIN{ printf "%.1f", u*100/s }')
    perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'utilise'=${utilise}KB;;;0;${dure}"

    if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
        echo "CRITICAL - ${libelle} : ${utilisateur_cible} à ${taux}% de son quota | ${perfdata}"; exit $CRITICAL
    elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
        echo "WARNING - ${libelle} : ${utilisateur_cible} à ${taux}% de son quota | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : ${utilisateur_cible} à ${taux}% de son quota | ${perfdata}"
    exit $OK
fi

command -v repquota >/dev/null 2>&1 || { echo "UNKNOWN - repquota introuvable (paquet quota)"; exit $UNKNOWN; }
option_mode="-u"
[[ "$mode" == "groupe" ]] && option_mode="-g"

sortie=$(timeout "$delai" repquota "$option_mode" "$point_montage" 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if echo "$sortie" | grep -qiE 'permission denied|must be run as root'; then
    echo "UNKNOWN - ${libelle} : droits root nécessaires"
    exit $UNKNOWN
fi
if [[ $code -ne 0 ]] || echo "$sortie" | grep -qiE 'not found|no such|quota.*not.*enabled'; then
    echo "UNKNOWN - ${libelle} : quotas non activés sur ${point_montage}"
    exit $UNKNOWN
fi

# repquota : compte -- utilisé souple dur grâce | fichiers souple dur grâce
resultat=$(awk -v seuil_w="$seuil_warning" -v seuil_c="$seuil_critical" -v exclusion="$exclusion" '
    /^[a-zA-Z_][a-zA-Z0-9_.-]*[[:space:]]+[-+][-+]/ {
        compte = $1
        if (exclusion != "" && compte ~ exclusion) next
        drapeaux = $2
        utilise = $3; souple = $4; dur = $5
        if (souple + 0 == 0) next
        total++
        taux = utilise * 100 / souple
        # Un « + » en première position signale un dépassement de la limite souple
        if (substr(drapeaux, 1, 1) == "+") { depassements++; liste_depassement = liste_depassement compte " " }
        if (dur + 0 > 0 && utilise >= dur) { bloques++; liste_bloques = liste_bloques compte " " }
        else if (taux >= seuil_c) { critiques++; liste_critiques = liste_critiques compte "(" int(taux) "%) " }
        else if (taux >= seuil_w) { avertis++; liste_avertis = liste_avertis compte "(" int(taux) "%) " }
    }
    END {
        printf "%d|%d|%d|%d|%d|%s|%s|%s", total+0, depassements+0, bloques+0, critiques+0, avertis+0,
               liste_bloques, liste_critiques, liste_avertis
    }
' <<< "$sortie")

IFS='|' read -r total depassements bloques critiques avertis liste_bloques liste_critiques liste_avertis <<< "$resultat"

if [[ "${total:-0}" -eq 0 ]]; then
    echo "UNKNOWN - ${libelle} : aucun compte avec quota défini sur ${point_montage}"
    exit $UNKNOWN
fi

perfdata="'comptes_bloques'=${bloques};;;0 'comptes_critiques'=${critiques};;;0 'comptes_avertis'=${avertis};;;0 'comptes'=${total};;;0"

# Un compte au-delà de la limite dure ne peut plus écrire du tout
if [[ "${bloques:-0}" -gt 0 ]]; then
    echo "CRITICAL - ${libelle} : ${bloques} compte(s) au quota dur, écritures bloquées : $(echo "$liste_bloques" | cut -c1-140)| ${perfdata}"
    exit $CRITICAL
fi
if [[ "${critiques:-0}" -gt 0 ]]; then
    echo "CRITICAL - ${libelle} : ${critiques} compte(s) au-delà de ${seuil_critical}% : $(echo "$liste_critiques" | cut -c1-140)| ${perfdata}"
    exit $CRITICAL
fi
if [[ "${avertis:-0}" -gt 0 ]]; then
    echo "WARNING - ${libelle} : ${avertis} compte(s) au-delà de ${seuil_warning}% : $(echo "$liste_avertis" | cut -c1-140)| ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${total} compte(s) avec quota, aucun proche de sa limite | ${perfdata}"
exit $OK
