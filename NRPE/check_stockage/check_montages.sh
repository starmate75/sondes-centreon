#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_montages.sh
# Description : Vérifie les montages d'un hôte Linux : systèmes de fichiers de
#               /etc/fstab absents, montages remontés en lecture seule alors
#               que fstab les veut en écriture, et points de montage bloqués
#               (NFS/CIFS figé, stat sans réponse)
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_montages.sh [-x <regex_exclusion>] [-f <fstab>]
#               [-t <timeout_stat>] [-l <libelle>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un noyau qui rencontre une erreur d'E/S sur ext4 (errors=remount-ro) ou un
# hyperviseur qui perd son stockage quelques secondes laisse le système de
# fichiers en lecture seule : la machine répond au ping, les disques ont de la
# place, et toutes les sondes d'occupation restent vertes pendant que plus
# rien ne s'écrit. Seul l'état du montage le révèle.
#
# Les trois contrôles sont CRITICAL : un montage absent, figé ou en lecture
# seule est une panne franche, sans zone intermédiaire.
#
# Prise en compte de fstab :
#   - lignes swap, noauto et points de montage « none » ignorés ;
#   - montage déclaré « ro » dans fstab : la lecture seule est voulue ;
#   - x-systemd.automount : le point de montage autofs suffit (montage à la
#     demande), il n'est pas exigé que le système de fichiers soit monté.
# Seuls les systèmes de fichiers sur support de données sont contrôlés en
# lecture seule (ext*, xfs, btrfs, vfat, NFS, CIFS…) : squashfs, iso9660 et
# les montages de credentials systemd sont en lecture seule par nature.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle complet :
#   ./check_montages.sh
#
#   En ignorant un montage USB et les volumes Docker :
#   ./check_montages.sh -x '^/media/|^/var/lib/docker/'
#
#   --- Intégration NRPE ---
#   command[check_montages]=/usr/lib/nagios/plugins/check_montages.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_montages
#
#   --- Intégration CMA ---
#   Commande Centreon :
#   /usr/lib/nagios/plugins/check_montages.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

readonly TYPES_DONNEES='^(ext2|ext3|ext4|xfs|btrfs|vfat|exfat|ntfs|ntfs3|f2fs|jfs|reiserfs|zfs|nfs|nfs4|cifs|smb3|ceph|glusterfs|fuse\.glusterfs|gfs2|ocfs2)$'

fstab="/etc/fstab"
exclusion=""
delai_stat=5
libelle="Montages"

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -x  Expression régulière des points de montage à ignorer
  -f  Fichier fstab à lire (défaut /etc/fstab)
  -t  Délai en secondes au-delà duquel un point de montage est jugé figé (défaut 5)
  -l  Libellé affiché dans la sortie
AIDE
}

while getopts "x:f:t:l:h" opt; do
    case $opt in
        x) exclusion="$OPTARG" ;;
        f) fstab="$OPTARG" ;;
        t) delai_stat="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v findmnt >/dev/null 2>&1 || { echo "UNKNOWN - findmnt introuvable (util-linux)"; exit $UNKNOWN; }
[[ -r "$fstab" ]] || { echo "UNKNOWN - ${fstab} illisible"; exit $UNKNOWN; }
[[ "$delai_stat" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Délai invalide (-t) : ${delai_stat}"; exit $UNKNOWN; }

# Décode les échappements octaux de fstab et de findmnt -r (\040 = espace)
decoder() {
    printf '%b' "$1"
}

# Joint une liste par des virgules (« ; » et « | » sont interdits dans la sortie)
joindre() {
    local IFS=,
    local liste="$*"
    echo "${liste//,/, }"
}

absents=()
lecture_seule=()
figes=()
nb_fstab=0
declare -A options_fstab

while read -r source cible type options _; do
    [[ -z "$source" || "$source" == \#* ]] && continue
    [[ "$type" == "swap" || "$cible" == "none" || "$cible" == "swap" ]] && continue
    cible=$(decoder "$cible")
    [[ -n "$exclusion" && "$cible" =~ $exclusion ]] && continue
    options_fstab["$cible"]="$options"
    [[ ",${options}," == *",noauto,"* ]] && continue
    nb_fstab=$((nb_fstab + 1))
    findmnt -rn --mountpoint "$cible" >/dev/null 2>&1 || absents+=("$cible")
done < "$fstab"

nb_controles=0
while read -r cible type options; do
    [[ -z "$cible" ]] && continue
    cible=$(decoder "$cible")
    [[ -n "$exclusion" && "$cible" =~ $exclusion ]] && continue
    [[ "$type" =~ $TYPES_DONNEES ]] || continue
    nb_controles=$((nb_controles + 1))

    # Un montage réseau figé bloque tout processus qui le touche (état D) :
    # stat dans un timeout est le seul moyen de le voir sans rester accroché
    if ! timeout -k 1 "$delai_stat" stat -f "$cible" >/dev/null 2>&1; then
        figes+=("$cible")
        continue
    fi

    if [[ ",${options}," == *",ro,"* ]]; then
        voulu="${options_fstab[$cible]:-}"
        [[ ",${voulu}," == *",ro,"* ]] && continue
        lecture_seule+=("${cible} (${type})")
    fi
done < <(findmnt -rn -o TARGET,FSTYPE,OPTIONS 2>/dev/null)

nb_absents=${#absents[@]}
nb_ro=${#lecture_seule[@]}
nb_figes=${#figes[@]}
perfdata="'absents'=${nb_absents};;1;0 'lecture_seule'=${nb_ro};;1;0 'figes'=${nb_figes};;1;0 'controles'=${nb_controles};;;0"

if (( nb_absents + nb_ro + nb_figes > 0 )); then
    message=""
    (( nb_ro > 0 )) && message+="lecture seule : $(joindre "${lecture_seule[@]}") / "
    (( nb_figes > 0 )) && message+="figé (stat > ${delai_stat}s) : $(joindre "${figes[@]}") / "
    (( nb_absents > 0 )) && message+="déclaré dans fstab mais non monté : $(joindre "${absents[@]}") / "
    echo "CRITICAL - ${libelle} : ${message% / } | ${perfdata}"
    exit $CRITICAL
fi

echo "OK - ${libelle} : ${nb_fstab} montage(s) fstab présents, ${nb_controles} système(s) de fichiers en écriture et réactifs | ${perfdata}"
exit $OK
