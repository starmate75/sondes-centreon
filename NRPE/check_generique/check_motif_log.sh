#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_motif_log.sh
# Description : Compte les occurrences d'une expression régulière dans un journal
#               depuis le passage précédent, à l'aide d'un curseur de position.
#               Gère la rotation du fichier et les motifs d'exclusion
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_motif_log.sh -f <fichier> -p <motif> [-E <exclusion>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-s] [-I] [-R] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly REPERTOIRE_CACHE="/var/cache/centreon"

fichier=""
motif=""
exclusion=""
seuil_warning=1
seuil_critical=""
libelle=""
afficher_ligne=0
insensible_casse=0
relire_tout=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -f <fichier> -p <motif> [options]

  -f  Fichier journal à analyser (obligatoire)
  -p  Expression régulière étendue à rechercher (obligatoire)
  -E  Expression régulière d'exclusion
  -w  Seuil warning en nombre d'occurrences (défaut 1)
  -c  Seuil critical en nombre d'occurrences
  -l  Libellé affiché dans la sortie
  -s  Afficher la dernière ligne correspondante
  -I  Recherche insensible à la casse
  -R  Relire tout le fichier au lieu de repartir du curseur
AIDE
}

while getopts "f:p:E:w:c:l:sIRh" opt; do
    case $opt in
        f) fichier="$OPTARG" ;;
        p) motif="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        s) afficher_ligne=1 ;;
        I) insensible_casse=1 ;;
        R) relire_tout=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$fichier" ]] && { echo "UNKNOWN - Fichier manquant (-f)"; exit $UNKNOWN; }
[[ -z "$motif"   ]] && { echo "UNKNOWN - Motif manquant (-p)";   exit $UNKNOWN; }
[[ ! -f "$fichier" ]] && { echo "UNKNOWN - Fichier introuvable : ${fichier}"; exit $UNKNOWN; }
[[ ! -r "$fichier" ]] && { echo "UNKNOWN - Fichier illisible : ${fichier}";   exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle=$(basename "$fichier")

mkdir -p "$REPERTOIRE_CACHE" 2>/dev/null
empreinte=$(echo "${fichier}_${motif}" | md5sum | cut -c1-16)
fichier_curseur="${REPERTOIRE_CACHE}/motif_log_${empreinte}.pos"

taille_actuelle=$(stat -c %s "$fichier" 2>/dev/null) || \
    { echo "UNKNOWN - Taille de ${fichier} illisible"; exit $UNKNOWN; }

position=0
inode_lu=""
if [[ $relire_tout -eq 0 && -r "$fichier_curseur" ]]; then
    read -r position inode_lu < "$fichier_curseur" 2>/dev/null
    [[ "$position" =~ ^[0-9]+$ ]] || position=0
fi

# Fichier plus petit qu'au passage précédent : rotation, on repart du début
# Fichier tronqué, ou remplacé par une rotation même s'il a déjà dépassé l'ancienne taille
inode=$(stat -c %i "$fichier" 2>/dev/null)
[[ $position -gt $taille_actuelle || ( -n "$inode_lu" && "$inode_lu" != "$inode" ) ]] && position=0

echo "$taille_actuelle $inode" 2>/dev/null > "$fichier_curseur" || \
    { echo "UNKNOWN - ${libelle} : position de lecture non mémorisable (${fichier_curseur})"; exit $UNKNOWN; }

if [[ $position -eq $taille_actuelle ]]; then
    echo "OK - ${libelle} : aucune nouvelle ligne | 'occurrences'=0;${seuil_warning};${seuil_critical};0 'lignes_lues'=0;;;0"
    exit $OK
fi

nouveau=$(tail -c "+$((position + 1))" "$fichier" 2>/dev/null)
lignes_lues=$(echo "$nouveau" | grep -c .)

arguments_grep=(-E)
[[ $insensible_casse -eq 1 ]] && arguments_grep+=(-i)

correspondances=$(echo "$nouveau" | grep "${arguments_grep[@]}" -- "$motif" 2>/dev/null)
if [[ -n "$exclusion" && -n "$correspondances" ]]; then
    correspondances=$(echo "$correspondances" | grep "${arguments_grep[@]}" -v -- "$exclusion" 2>/dev/null)
fi

occurrences=$(echo "$correspondances" | grep -c .)
perfdata="'occurrences'=${occurrences};${seuil_warning};${seuil_critical};0 'lignes_lues'=${lignes_lues};;;0"

detail=""
if [[ $afficher_ligne -eq 1 && $occurrences -gt 0 ]]; then
    derniere=$(echo "$correspondances" | tail -1)
    # Ligne longue : début et fin conservés, la cause est souvent en fin de ligne
    (( ${#derniere} > 200 )) && derniere="${derniere:0:80} … ${derniere: -120}"
    detail=" - dernière : ${derniere}"
fi

# Compare un nombre d'occurrences à un seuil, seuil vide = jamais atteint
atteint() {
    local v="$1" s="$2"
    [[ -z "$s" ]] && return 1
    [[ "$v" -ge "$s" ]]
}

if atteint "$occurrences" "$seuil_critical"; then
    echo "CRITICAL - ${libelle} : ${occurrences} occurrence(s) de '${motif}'${detail} | ${perfdata}"
    exit $CRITICAL
elif atteint "$occurrences" "$seuil_warning"; then
    echo "WARNING - ${libelle} : ${occurrences} occurrence(s) de '${motif}'${detail} | ${perfdata}"
    exit $WARNING
fi

echo "OK - ${libelle} : ${occurrences} occurrence(s) sur ${lignes_lues} nouvelle(s) ligne(s) | ${perfdata}"
exit $OK
