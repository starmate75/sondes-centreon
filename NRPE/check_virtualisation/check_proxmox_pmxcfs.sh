#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_proxmox_pmxcfs.sh
# Description : Contrôle le système de fichiers de grappe d'un nœud Proxmox VE
#               (/etc/pve) : monté, inscriptible, et base interne de taille
#               raisonnable
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_proxmox_pmxcfs.sh [-w <n>] [-c <n>] [-B] [-b <valeur>]
#               [-j <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Toute la configuration d'une grappe tient dans un fichier SQLite,
# /var/lib/pve-cluster/config.db, monté en /etc/pve. Sans quorum, il passe en
# lecture seule. Perdu, avec un nœud unique, il emporte la définition de toutes
# les machines ; les disques, eux, sont toujours là, sans mode d'emploi.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - /etc/pve non monté, ou lecture bloquée → CRITICAL
#   - /etc/pve en lecture seule → CRITICAL : quorum perdu
#   - config.db ≥ -w / -c Mo (défaut 64 / 110)
#   - aucune copie de config.db ou de /etc/pve depuis -j jours (défaut 35) →
#     WARNING, sauf avec -B
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Copies faites par un script maison :
#   ./check_proxmox_pmxcfs.sh -b /srv/sauvegardes/pve -j 8
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_proxmox_pmxcfs]=/usr/bin/sudo /usr/lib/nagios/plugins/check_proxmox_pmxcfs.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=64
seuil_critical=110
sans_sauvegarde=0
copies="/var/lib/pve-cluster/backup /root /var/backups"
jours=35

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Taille de config.db avant WARNING, en Mo (défaut 64)
  -c  Taille de config.db avant CRITICAL, en Mo (défaut 110 ; limite de Proxmox
      : 128)
  -B  Ne pas exiger une copie récente de config.db
  -b  Répertoires où chercher une copie de config.db, séparés par des espaces
  -j  Âge de la copie avant WARNING, en jours (défaut 35)
AIDE
}

while getopts "w:c:Bb:j:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        B) sans_sauvegarde=1 ;;
        b) copies="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical jours; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="pmxcfs"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
}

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
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
}

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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

exiger_root
base=/var/lib/pve-cluster/config.db
[[ -e "$base" ]] || { echo "UNKNOWN - ${prefixe} : ${base} absent, ce n'est pas un nœud Proxmox VE"; exit $UNKNOWN; }
if ! mountpoint -q /etc/pve; then signaler $CRITICAL "/etc/pve non monté (service pve-cluster)"
elif ! timeout 5 ls /etc/pve/nodes >/dev/null 2>&1; then signaler $CRITICAL "/etc/pve ne répond plus"
# Le montage reste « rw » sans quorum : seul un essai d'écriture le révèle, sur un fichier que Proxmox ignore
elif ! timeout 5 bash -c 'f=/etc/pve/.sonde_$$; : > "$f" && rm -f "$f"' 2>/dev/null && ! timeout 5 bash -c 'd=/etc/pve/sonde_$$; mkdir "$d" && rmdir "$d"' 2>/dev/null; then signaler $CRITICAL "/etc/pve en lecture seule : quorum perdu, aucune configuration ne peut changer"; fi
taille=$(stat -c %s "$base"); taille_mo=$((taille / 1048576))
comparer "$taille_mo" "$seuil_warning" "$seuil_critical" "config.db pèse ${taille_mo} Mo"
copie=0
if (( sans_sauvegarde == 0 )); then
    # shellcheck disable=SC2086
    copie=$(find $copies -maxdepth 3 -type f \( -name '*config*.db*' -o -name '*config*.sql*' -o -name '*pve*.tar*' -o -name '*pve*.tgz' -o -name '*pve*.zst' \) -printf '%T@\n' 2>/dev/null | sort -n | tail -n 1); copie=${copie%.*}
    if [[ -z "$copie" ]]; then signaler $WARNING "aucune copie de la configuration trouvée (${copies})"
    else age_j=$(( ($(date +%s) - copie) / 86400 )); comparer "$age_j" "$jours" "" "dernière copie de la configuration vieille de ${age_j} j"; fi
fi
invites=$(find /etc/pve/nodes -name '[0-9]*.conf' 2>/dev/null | wc -l)
mesure taille_base "$taille" "B" "$((${seuil_warning%.*} * 1048576))" "$((${seuil_critical%.*} * 1048576))"
mesure machines "$invites"
conclure "/etc/pve inscriptible, ${invites} machine(s) définie(s), base de $(octets "$taille")"
