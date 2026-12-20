#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_sauvegarde_etcd.sh
# Description : Vérifie les sauvegardes d'etcd d'un cluster Kubernetes : âge et
#               taille plausible de la dernière archive copiée hors du cluster
#               (filer SeaweedFS), ou âge et intégrité de la dernière archive
#               locale d'un control plane (instantané etcd lisible)
# Date        : 2026-10-18
# Version     : 1.0
# Usage       : ./check_k8s_sauvegarde_etcd.sh -m <distante|locale> [-H <hote>]
#               [-P <port>] [-D <dossier>] [-M <regex_nom>] [-r <ratio_min>]
#               [-w <heures>] [-c <heures>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

mode="distante"
hote=""
port=8888
dossier=""
motif='^etcd-.*\.tar\.gz$'
ratio_min=50
seuil_warning=26
seuil_critical=50
libelle="Sauvegarde etcd"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        distante dernière archive du dossier d'un filer SeaweedFS : âge, et
                 taille comparée à la médiane des précédentes (une archive
                 tronquée ou un instantané vide se voient là) (défaut)
        locale   dernière archive d'un dossier local : âge, gzip intègre,
                 instantané etcd présent et lisible par etcdutl
  -H  Hôte du filer SeaweedFS (mode distante, obligatoire)
  -P  Port du filer (défaut 8888)
  -D  Dossier : chemin sur le filer (défaut /sauvegardes/etcd) ou dossier
      local (défaut /var/backups/etcd)
  -M  Regex des noms d'archive (défaut ^etcd-.*\.tar\.gz$)
  -r  Taille minimale de la dernière archive, en % de la médiane des
      précédentes (mode distante, défaut 50)
  -w  Âge warning en heures (défaut 26)
  -c  Âge critical en heures (défaut 50)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

En haute disponibilité, seul le leader du moment sauvegarde : l'archive locale
d'un control plane qui n'est pas leader vieillit normalement. Superviser alors
la copie distante, qui réunit les archives de tous les control planes.
Mode locale : root nécessaire pour lire les archives.
AIDE
}

while getopts "m:H:P:D:M:r:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        H) hote="$OPTARG" ;;
        P) port="$OPTARG" ;;
        D) dossier="$OPTARG" ;;
        M) motif="$OPTARG" ;;
        r) ratio_min="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

# Compare un âge en heures aux seuils et ajoute un éventuel défaut constaté à côté
conclure() {
    local heures="$1" detail="$2" defaut="$3" perfdata="$4"
    if [[ "$heures" -ge "$seuil_critical" ]]; then
        echo "CRITICAL - ${libelle} : ${detail}${defaut:+ / ${defaut}} | ${perfdata}"; exit $CRITICAL
    elif [[ -n "$defaut" || "$heures" -ge "$seuil_warning" ]]; then
        echo "WARNING - ${libelle} : ${detail}${defaut:+ / ${defaut}} | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : ${detail} | ${perfdata}"
    exit $OK
}

case "$mode" in
    distante)
        command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }
        command -v jq   >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
        [[ -z "$hote" ]] && { echo "UNKNOWN - Hôte du filer manquant (-H)"; exit $UNKNOWN; }
        [[ -z "$dossier" ]] && dossier="/sauvegardes/etcd"
        url="http://${hote}:${port}${dossier%/}/?limit=10000"
        # Le filer renvoie la liste en JSON quand on la demande explicitement
        sortie=$(curl -fsS -m "$delai" -H 'Accept: application/json' "$url" 2>&1)
        if [[ $? -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : filer injoignable ou dossier absent (${url%%\?*}) : $(echo "$sortie" | head -1 | cut -c1-100)"; exit $CRITICAL
        fi
        # Mtime porte des nanosecondes et un décalage horaire : date -d s'en charge, pas jq
        lignes=$(echo "$sortie" | jq -r --arg motif "$motif" --arg sep "$SEP" '[.Entries[]?
            | select((.FullPath | split("/") | last) | test($motif))] | sort_by(.Mtime)[]
            | [(.FullPath | split("/") | last), .Mtime, (.FileSize // 0)] | map(tostring) | join($sep)')
        [[ -z "$lignes" ]] && { echo "CRITICAL - ${libelle} : aucune archive dans ${dossier}"; exit $CRITICAL; }

        nombre=$(echo "$lignes" | grep -c .)
        IFS="$SEP" read -r nom horodatage taille <<< "$(echo "$lignes" | tail -1)"
        epoque=$(date -d "$horodatage" +%s 2>/dev/null)
        [[ -z "$epoque" ]] && { echo "UNKNOWN - ${libelle} : date illisible (${horodatage})"; exit $UNKNOWN; }
        heures=$(( ($(date +%s) - epoque) / 3600 ))
        mediane=$(echo "$lignes" | head -n -1 | awk -F"$SEP" '{ print $3 }' | sort -n \
                  | awk '{ v[NR] = $1 } END { if (NR) print (NR % 2 ? v[(NR + 1) / 2] : int((v[NR / 2] + v[NR / 2 + 1]) / 2)); else print 0 }')
        mo=$(( taille / 1048576 ))

        defaut=""
        if [[ "$mediane" -gt 0 && $(( taille * 100 / mediane )) -lt "$ratio_min" ]]; then
            defaut="archive anormalement petite (${mo} Mo pour une médiane de $(( mediane / 1048576 )) Mo)"
        fi
        perfdata="'age'=${heures}h;${seuil_warning};${seuil_critical};0 'taille'=${taille}B;;;0 'archives'=${nombre};;;0"
        conclure "$heures" "${nom} il y a ${heures} h (${mo} Mo, ${nombre} archive(s) sur le filer)" "$defaut" "$perfdata"
        ;;

    locale)
        [[ -z "$dossier" ]] && dossier="/var/backups/etcd"
        [[ -d "$dossier" ]] || { echo "CRITICAL - ${libelle} : dossier ${dossier} absent"; exit $CRITICAL; }
        [[ -r "$dossier" && -x "$dossier" ]] || { echo "UNKNOWN - ${libelle} : ${dossier} illisible (droits root nécessaires)"; exit $UNKNOWN; }
        derniere=$(find "$dossier" -maxdepth 1 -type f -printf '%T@ %f\n' 2>/dev/null | sort -n \
                   | awk '{ print $2 }' | grep -E "$motif" | tail -1)
        [[ -z "$derniere" ]] && { echo "CRITICAL - ${libelle} : aucune archive dans ${dossier}"; exit $CRITICAL; }
        chemin="${dossier%/}/${derniere}"
        heures=$(( ($(date +%s) - $(stat -c %Y "$chemin")) / 3600 ))
        mo=$(( $(stat -c %s "$chemin") / 1048576 ))

        defaut=""
        if ! gzip -t "$chemin" 2>/dev/null; then
            defaut="archive corrompue (gzip)"
        elif ! tar -tzf "$chemin" 2>/dev/null | grep -qE '(^|/)etcd\.db$'; then
            defaut="instantané etcd.db absent de l'archive"
        elif command -v etcdutl >/dev/null 2>&1; then
            # Lecture réelle de l'instantané : en-tête, hachage et nombre de clés
            travail=$(mktemp -d) || { echo "UNKNOWN - ${libelle} : mktemp impossible"; exit $UNKNOWN; }
            trap 'rm -rf "$travail"' EXIT
            if tar -xzf "$chemin" -C "$travail" --wildcards '*etcd.db' 2>/dev/null; then
                cles=$(timeout "$delai" etcdutl snapshot status "$(find "$travail" -name etcd.db | head -1)" -w json 2>/dev/null \
                       | sed -n 's/.*"totalKey":\([0-9]*\).*/\1/p')
                if [[ -z "$cles" ]]; then defaut="instantané etcd illisible par etcdutl"
                elif [[ "$cles" -eq 0 ]]; then defaut="instantané etcd vide (0 clé)"; fi
            else
                defaut="extraction de etcd.db impossible"
            fi
        fi
        perfdata="'age'=${heures}h;${seuil_warning};${seuil_critical};0 'taille'=${mo}MB;;;0"
        detail="${derniere} il y a ${heures} h (${mo} Mo${cles:+, ${cles} clés})"
        # Une archive inexploitable équivaut à aucune sauvegarde
        [[ -n "$defaut" ]] && { echo "CRITICAL - ${libelle} : ${detail} / ${defaut} | ${perfdata}"; exit $CRITICAL; }
        conclure "$heures" "$detail" "" "$perfdata"
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (distante, locale)"
        exit $UNKNOWN
        ;;
esac
