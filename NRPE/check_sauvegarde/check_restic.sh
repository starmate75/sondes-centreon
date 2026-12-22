#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_restic.sh
# Description : Supervise un dépôt Restic : âge du dernier instantané, intégrité
#               du dépôt et volume stocké. Le contrôle d'intégrité est espacé par
#               un cache, car il lit réellement les données
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_restic.sh -r <depot> -m <age|integrite|taille|nombre>
#               [-P <fichier_motdepasse>] [-w <warn>] [-c <crit>] [-H <hote_filtre>]
#               [-p <pourcentage_lu>] [-I <intervalle_heures>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly REPERTOIRE_CACHE="/var/cache/centreon"

depot=""
mode=""
fichier_motdepasse=""
seuil_warning=""
seuil_critical=""
hote_filtre=""
pourcentage_lu="1"
intervalle_heures=24
libelle=""
delai=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -r <depot> -m <mode> [options]

  -r  Dépôt Restic, ex: /mnt/nas/restic ou s3:... (obligatoire)
  -m  Mode (obligatoire) :
        age       âge en heures du dernier instantané
        integrite contrôle du dépôt avec lecture partielle des données
        taille    volume total stocké en Go
        nombre    nombre d'instantanés
  -P  Fichier contenant le mot de passe du dépôt (sinon RESTIC_PASSWORD_FILE ou RESTIC_PASSWORD)
  -w  Seuil warning
  -c  Seuil critical
  -H  Ne considérer que les instantanés de cet hôte
  -p  Pourcentage de données relues en mode integrite (défaut 1)
  -I  Intervalle minimal en heures entre deux contrôles d'intégrité (défaut 24)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 50)
AIDE
}

while getopts "r:m:P:w:c:H:p:I:l:t:h" opt; do
    case $opt in
        r) depot="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        P) fichier_motdepasse="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        H) hote_filtre="$OPTARG" ;;
        p) pourcentage_lu="$OPTARG" ;;
        I) intervalle_heures="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$depot" ]] && { echo "UNKNOWN - Dépôt manquant (-r)"; exit $UNKNOWN; }
[[ -z "$mode"  ]] && { echo "UNKNOWN - Mode manquant (-m)";  exit $UNKNOWN; }
command -v restic >/dev/null 2>&1 || { echo "UNKNOWN - restic introuvable"; exit $UNKNOWN; }
command -v jq >/dev/null 2>&1     || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
[[ -n "$fichier_motdepasse" ]] && export RESTIC_PASSWORD_FILE="$fichier_motdepasse"

# Compare une valeur à un seuil, seuil vide = jamais atteint
depasse() {
    local v="$1" s="$2"
    [[ -z "$s" ]] && return 1
    awk -v v="$v" -v s="$s" 'BEGIN { exit !(v >= s) }'
}

# Exécute restic sur le dépôt demandé
restic_json() {
    timeout "$delai" restic -r "$depot" --no-lock "$@" 2>&1 | \
        awk '/^[[{]/ { json = 1 } { l[NR] = $0; if (json) print } END { if (!json) for (i = 1; i <= NR; i++) print l[i] }'
    return "${PIPESTATUS[0]}"
}

case "$mode" in
    age|nombre)
        [[ -z "$libelle" ]] && libelle="Instantanés Restic"
        arguments=(snapshots --json)
        [[ -n "$hote_filtre" ]] && arguments+=(--host "$hote_filtre")
        sortie=$(restic_json "${arguments[@]}")
        code=$?

        if [[ $code -eq 124 ]]; then
            echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL
        fi
        if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : dépôt inaccessible ($(echo "$sortie" | head -1 | cut -c1-120))"
            exit $CRITICAL
        fi

        nombre=$(echo "$sortie" | jq -r 'length')
        if [[ "$nombre" -eq 0 ]]; then
            echo "CRITICAL - ${libelle} : aucun instantané dans le dépôt"
            exit $CRITICAL
        fi

        if [[ "$mode" == "nombre" ]]; then
            perfdata="'instantanes'=${nombre};${seuil_warning};${seuil_critical};0"
            # Un nombre d'instantanés trop BAS est le signal d'alerte
            if [[ -n "$seuil_critical" ]] && [[ "$nombre" -le "$seuil_critical" ]]; then
                echo "CRITICAL - ${libelle} : ${nombre} instantané(s) | ${perfdata}"; exit $CRITICAL
            elif [[ -n "$seuil_warning" ]] && [[ "$nombre" -le "$seuil_warning" ]]; then
                echo "WARNING - ${libelle} : ${nombre} instantané(s) | ${perfdata}"; exit $WARNING
            fi
            echo "OK - ${libelle} : ${nombre} instantané(s) | ${perfdata}"
            exit $OK
        fi

        derniere_date=$(echo "$sortie" | jq -r 'sort_by(.time) | last | .time')
        horodatage=$(date -d "$derniere_date" +%s 2>/dev/null)
        [[ -z "$horodatage" ]] && { echo "UNKNOWN - ${libelle} : date illisible (${derniere_date})"; exit $UNKNOWN; }
        age=$(( ($(date +%s) - horodatage) / 3600 ))
        hote_dernier=$(echo "$sortie" | jq -r 'sort_by(.time) | last | .hostname // "?"')

        perfdata="'age_heures'=${age};${seuil_warning};${seuil_critical};0 'instantanes'=${nombre};;;0"
        if depasse "$age" "$seuil_critical"; then
            echo "CRITICAL - ${libelle} : dernier instantané il y a ${age}h (${hote_dernier}) | ${perfdata}"; exit $CRITICAL
        elif depasse "$age" "$seuil_warning"; then
            echo "WARNING - ${libelle} : dernier instantané il y a ${age}h (${hote_dernier}) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : dernier instantané il y a ${age}h (${hote_dernier}), ${nombre} au total | ${perfdata}"
        exit $OK
        ;;

    taille)
        [[ -z "$libelle" ]] && libelle="Volume Restic"
        sortie=$(restic_json stats --json)
        if [[ $? -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : dépôt inaccessible"; exit $CRITICAL
        fi
        octets=$(echo "$sortie" | jq -r '.total_size // 0')
        go=$(awk -v o="$octets" 'BEGIN{ printf "%.2f", o/1073741824 }')
        fichiers=$(echo "$sortie" | jq -r '.total_file_count // 0')

        perfdata="'taille'=${go}GB;${seuil_warning};${seuil_critical};0 'fichiers'=${fichiers};;;0"
        if depasse "$go" "$seuil_critical"; then
            echo "CRITICAL - ${libelle} : ${go} Go | ${perfdata}"; exit $CRITICAL
        elif depasse "$go" "$seuil_warning"; then
            echo "WARNING - ${libelle} : ${go} Go | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${go} Go pour ${fichiers} fichier(s) | ${perfdata}"
        exit $OK
        ;;

    integrite)
        [[ -z "$libelle" ]] && libelle="Intégrité Restic"
        mkdir -p "$REPERTOIRE_CACHE" 2>/dev/null
        empreinte=$(echo "$depot" | md5sum | cut -c1-16)
        fichier_cache="${REPERTOIRE_CACHE}/restic_integrite_${empreinte}.dat"
        maintenant=$(date +%s)

        # Le contrôle relit les données : on l'espace et on rejoue le dernier résultat entre-temps
        if [[ -r "$fichier_cache" ]]; then
            IFS='|' read -r date_controle code_controle message_controle < "$fichier_cache"
            if [[ -n "$date_controle" ]] && \
               [[ $(( (maintenant - date_controle) / 3600 )) -lt $intervalle_heures ]]; then
                age_resultat=$(( (maintenant - date_controle) / 3600 ))
                case "$code_controle" in
                    0) echo "OK - ${libelle} : dépôt sain (contrôle d'il y a ${age_resultat}h) | 'integrite'=1;;;0;1"; exit $OK ;;
                    *) echo "CRITICAL - ${libelle} : ${message_controle} (contrôle d'il y a ${age_resultat}h) | 'integrite'=0;;;0;1"; exit $CRITICAL ;;
                esac
            fi
        fi

        sortie=$(restic_json check --read-data-subset="${pourcentage_lu}%")
        code=$?
        if [[ $code -eq 124 ]]; then
            echo "UNKNOWN - ${libelle} : contrôle interrompu après ${delai}s"
            exit $UNKNOWN
        fi

        if [[ $code -eq 0 ]]; then
            echo "${maintenant}|0|sain" > "$fichier_cache" 2>/dev/null
            echo "OK - ${libelle} : dépôt sain (${pourcentage_lu}% des données relues) | 'integrite'=1;;;0;1"
            exit $OK
        fi

        resume=$(echo "$sortie" | grep -iE 'error|damaged|missing' | head -1 | cut -c1-120)
        [[ -z "$resume" ]] && resume="contrôle en échec"
        echo "${maintenant}|1|${resume}" > "$fichier_cache" 2>/dev/null
        echo "CRITICAL - ${libelle} : ${resume} | 'integrite'=0;;;0;1"
        exit $CRITICAL
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (age, integrite, taille, nombre)"
        exit $UNKNOWN
        ;;
esac
