#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rsync_miroir.sh
# Description : Mesure l'écart entre une source et sa copie miroir avec un rsync
#               à blanc : fichiers à transférer, fichiers à supprimer et volume
#               concerné. Ne modifie jamais la destination
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_rsync_miroir.sh -s <source> -d <destination>
#               [-w <warn>] [-c <crit>] [-e <exclusion>] [-D] [-o <options>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

source_miroir=""
destination=""
seuil_warning=""
seuil_critical=""
exclusions=()
comparer_suppressions=0
options_supplementaires=""
libelle=""
delai=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -s <source> -d <destination> [options]

  -s  Source, locale ou distante (obligatoire)
  -d  Destination miroir, locale ou distante (obligatoire)
  -w  Seuil warning en nombre de fichiers en écart
  -c  Seuil critical en nombre de fichiers en écart
  -e  Motif d'exclusion rsync (répétable)
  -D  Compter aussi les fichiers à supprimer côté destination (--delete)
  -o  Options rsync supplémentaires, ex: '-z --bwlimit=5000'
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 50)

La comparaison est faite à blanc (--dry-run) : la destination n'est jamais modifiée.
AIDE
}

while getopts "s:d:w:c:e:o:l:t:Dh" opt; do
    case $opt in
        s) source_miroir="$OPTARG" ;;
        d) destination="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        e) exclusions+=("$OPTARG") ;;
        o) options_supplementaires="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        D) comparer_suppressions=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$source_miroir" ]] && { echo "UNKNOWN - Source manquante (-s)";      exit $UNKNOWN; }
[[ -z "$destination"   ]] && { echo "UNKNOWN - Destination manquante (-d)"; exit $UNKNOWN; }
command -v rsync >/dev/null 2>&1 || { echo "UNKNOWN - rsync introuvable"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Miroir"

arguments=(-a --dry-run --out-format='%o %n')
[[ $comparer_suppressions -eq 1 ]] && arguments+=(--delete)
for motif in "${exclusions[@]}"; do
    arguments+=(--exclude="$motif")
done
# shellcheck disable=SC2206
[[ -n "$options_supplementaires" ]] && arguments+=($options_supplementaires)

sortie=$(timeout "$delai" rsync "${arguments[@]}" "$source_miroir" "$destination" 2>&1)
code=$?

if [[ $code -eq 124 ]]; then
    echo "CRITICAL - ${libelle} : comparaison interrompue après ${delai}s"
    exit $CRITICAL
fi
# 24 : fichiers disparus pendant le parcours, la comparaison reste valable
if [[ $code -ne 0 && $code -ne 24 ]]; then
    echo "CRITICAL - ${libelle} : rsync en échec ($(echo "$sortie" | grep -iE 'error|refused|denied' | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

# rsync termine les répertoires par « / » dans %n : on ne compte que les fichiers
a_envoyer=$(echo "$sortie" | grep -E '^(send|recv) ' | grep -cvE '/$')
a_supprimer=$(echo "$sortie" | grep -E '^del\.' | grep -cvE '/$')
ecart=$((a_envoyer + a_supprimer))

[[ -z "$seuil_warning"  ]] && seuil_warning=1
[[ -z "$seuil_critical" ]] && seuil_critical=100

perfdata="'ecart'=${ecart};${seuil_warning};${seuil_critical};0 'a_transferer'=${a_envoyer};;;0 'a_supprimer'=${a_supprimer};;;0"

detail=""
if [[ $ecart -gt 0 ]]; then
    premier=$(echo "$sortie" | grep -E '^(send|recv|del\.)' | grep -vE '/$' | head -1 | cut -c1-100)
    detail=" - ex: ${premier}"
fi

if [[ "$ecart" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${ecart} fichier(s) en écart (${a_envoyer} à transférer, ${a_supprimer} à supprimer)${detail} | ${perfdata}"
    exit $CRITICAL
elif [[ "$ecart" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${ecart} fichier(s) en écart (${a_envoyer} à transférer, ${a_supprimer} à supprimer)${detail} | ${perfdata}"
    exit $WARNING
fi

echo "OK - ${libelle} : source et destination alignées | ${perfdata}"
exit $OK
