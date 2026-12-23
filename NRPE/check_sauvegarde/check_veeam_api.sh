#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_veeam_api.sh
# Description : Supervise Veeam Backup & Replication par son API REST v1 :
#               résultat des jobs, âge de la dernière sauvegarde réussie et
#               espace restant sur les dépôts
# Date        : 2026-12-23
# Version     : 1.1
# Usage       : ./check_veeam_api.sh -H <hote> -u <utilisateur> -p <motdepasse>
#               -m <jobs|sessions|depots> [-P <port>] [-w <warn>] [-c <crit>]
#               [-f <regex_filtre>] [-l <libelle>] [-k] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly VERSION_API="1.1-rev0"

hote=""
port=9419
utilisateur=""
motdepasse=""
mode=""
seuil_warning=""
seuil_critical=""
filtre=""
libelle=""
ignorer_certificat=0
delai=30

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <hote> -u <utilisateur> -p <motdepasse> -m <mode> [options]

  -H  Serveur Veeam Backup & Replication (obligatoire)
  -u  Utilisateur (obligatoire)
  -p  Mot de passe (obligatoire)
  -m  Mode (obligatoire) :
        jobs     nombre de jobs dont le dernier résultat est en échec
        sessions âge en heures de la dernière session réussie
        depots   pourcentage d'espace utilisé du dépôt le plus rempli
  -P  Port de l'API (défaut 9419)
  -w  Seuil warning
  -c  Seuil critical
  -f  Ne considérer que les objets dont le nom correspond à cette regex
  -l  Libellé affiché dans la sortie
  -k  Accepter un certificat non vérifiable (fréquent sur Veeam)
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "H:P:u:p:m:w:c:f:l:t:kh" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        P) port="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        p) motdepasse="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        k) ignorer_certificat=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$hote"       ]] && { echo "UNKNOWN - Serveur manquant (-H)";     exit $UNKNOWN; }
[[ -z "$utilisateur" ]] && { echo "UNKNOWN - Utilisateur manquant (-u)"; exit $UNKNOWN; }
[[ -z "$motdepasse" ]] && { echo "UNKNOWN - Mot de passe manquant (-p)"; exit $UNKNOWN; }
[[ -z "$mode"       ]] && { echo "UNKNOWN - Mode manquant (-m)";         exit $UNKNOWN; }
command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

racine="https://${hote}:${port}"
arguments=(-s -S --max-time "$delai")
[[ $ignorer_certificat -eq 1 ]] && arguments+=(-k)

jeton=$(curl "${arguments[@]}" -X POST "${racine}/api/oauth2/token" \
    -H "x-api-version: ${VERSION_API}" \
    -H "Content-Type: application/x-www-form-urlencoded" \
    --data-urlencode "grant_type=password" \
    --data-urlencode "username=${utilisateur}" \
    --config <(option_curl data-urlencode "password=${motdepasse}") 2>/dev/null | jq -r '.access_token // empty' 2>/dev/null)

if [[ -z "$jeton" ]]; then
    echo "CRITICAL - Veeam ${hote} : authentification refusée ou API injoignable"
    exit $CRITICAL
fi

# Interroge un point d'entrée de l'API avec le jeton obtenu
interroger() {
    curl "${arguments[@]}" -X GET "${racine}$1" \
        -H "x-api-version: ${VERSION_API}" \
        --config <(option_curl header "Authorization: Bearer ${jeton}") \
        -H "Accept: application/json" 2>/dev/null
}

# Compare une valeur à un seuil, seuil vide = jamais atteint
depasse() {
    local v="$1" s="$2"
    [[ -z "$s" ]] && return 1
    awk -v v="$v" -v s="$s" 'BEGIN { exit !(v >= s) }'
}

case "$mode" in
    jobs)
        [[ -z "$libelle" ]] && libelle="Jobs Veeam"
        reponse=$(interroger "/api/v1/jobs/states")
        [[ -z "$reponse" ]] && { echo "UNKNOWN - ${libelle} : réponse vide de l'API"; exit $UNKNOWN; }

        filtre_jq='.data'
        [[ -n "$filtre" ]] && filtre_jq=".data | map(select(.name | test(\"${filtre}\")))"

        total=$(echo "$reponse" | jq -r "${filtre_jq} | length" 2>/dev/null)
        [[ -z "$total" || "$total" == "null" ]] && { echo "UNKNOWN - ${libelle} : réponse illisible"; exit $UNKNOWN; }
        [[ "$total" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun job ne correspond au filtre"; exit $UNKNOWN; }

        echecs=$(echo "$reponse" | jq -r "${filtre_jq} | map(select(.lastResult == \"Failed\")) | length" 2>/dev/null)
        avertissements=$(echo "$reponse" | jq -r "${filtre_jq} | map(select(.lastResult == \"Warning\")) | length" 2>/dev/null)
        noms_echecs=$(echo "$reponse" | jq -r "${filtre_jq} | map(select(.lastResult == \"Failed\")) | .[].name" 2>/dev/null | paste -sd' ' -)

        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1

        perfdata="'jobs_echec'=${echecs};${seuil_warning};${seuil_critical};0 'jobs_avertissement'=${avertissements};;;0 'jobs_total'=${total};;;0"

        if depasse "$echecs" "$seuil_critical"; then
            echo "CRITICAL - ${libelle} : ${echecs}/${total} en échec (${noms_echecs}) | ${perfdata}"
            exit $CRITICAL
        elif depasse "$echecs" "$seuil_warning"; then
            echo "WARNING - ${libelle} : ${echecs}/${total} en échec (${noms_echecs}) | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} job(s), ${echecs} en échec, ${avertissements} avertissement(s) | ${perfdata}"
        exit $OK
        ;;

    sessions)
        [[ -z "$libelle" ]] && libelle="Dernière sauvegarde Veeam"
        reponse=$(interroger "/api/v1/sessions?limit=200&orderColumn=CreationTime&orderAsc=false")
        [[ -z "$reponse" ]] && { echo "UNKNOWN - ${libelle} : réponse vide de l'API"; exit $UNKNOWN; }

        filtre_jq='.data | map(select(.result.result == "Success"))'
        [[ -n "$filtre" ]] && filtre_jq=".data | map(select(.result.result == \"Success\" and (.name | test(\"${filtre}\"))))"

        derniere=$(echo "$reponse" | jq -r "${filtre_jq} | sort_by(.endTime) | last | .endTime // empty" 2>/dev/null)
        if [[ -z "$derniere" ]]; then
            echo "CRITICAL - ${libelle} : aucune session réussie trouvée"
            exit $CRITICAL
        fi

        horodatage=$(date -d "$derniere" +%s 2>/dev/null)
        [[ -z "$horodatage" ]] && { echo "UNKNOWN - ${libelle} : date illisible (${derniere})"; exit $UNKNOWN; }
        age=$(( ($(date +%s) - horodatage) / 3600 ))

        perfdata="'age_heures'=${age};${seuil_warning};${seuil_critical};0"
        nom_session=$(echo "$reponse" | jq -r "${filtre_jq} | sort_by(.endTime) | last | .name // \"?\"" 2>/dev/null)

        if depasse "$age" "$seuil_critical"; then
            echo "CRITICAL - ${libelle} : ${age}h (${nom_session}) | ${perfdata}"
            exit $CRITICAL
        elif depasse "$age" "$seuil_warning"; then
            echo "WARNING - ${libelle} : ${age}h (${nom_session}) | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${libelle} : ${age}h (${nom_session}) | ${perfdata}"
        exit $OK
        ;;

    depots)
        [[ -z "$libelle" ]] && libelle="Dépôts Veeam"
        reponse=$(interroger "/api/v1/backupInfrastructure/repositories/states")
        [[ -z "$reponse" ]] && { echo "UNKNOWN - ${libelle} : réponse vide de l'API"; exit $UNKNOWN; }

        filtre_jq='.data'
        [[ -n "$filtre" ]] && filtre_jq=".data | map(select(.name | test(\"${filtre}\")))"

        nombre=$(echo "$reponse" | jq -r "${filtre_jq} | length" 2>/dev/null)
        [[ -z "$nombre" || "$nombre" == "null" || "$nombre" -eq 0 ]] && \
            { echo "UNKNOWN - ${libelle} : aucun dépôt ne correspond"; exit $UNKNOWN; }

        # capacityGB et freeGB : on calcule le taux d'occupation du dépôt le plus rempli
        pire=$(echo "$reponse" | jq -r "${filtre_jq} | map(select(.capacityGB > 0) | {nom: .name, taux: ((.capacityGB - .freeGB) / .capacityGB * 100)}) | sort_by(.taux) | last" 2>/dev/null)
        [[ -z "$pire" || "$pire" == "null" ]] && { echo "UNKNOWN - ${libelle} : capacités illisibles"; exit $UNKNOWN; }

        nom_depot=$(echo "$pire" | jq -r '.nom')
        taux=$(echo "$pire" | jq -r '.taux' | awk '{ printf "%.1f", $1 }')

        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'depots'=${nombre};;;0"

        if depasse "$taux" "$seuil_critical"; then
            echo "CRITICAL - ${libelle} : ${nom_depot} occupé à ${taux}% | ${perfdata}"
            exit $CRITICAL
        elif depasse "$taux" "$seuil_warning"; then
            echo "WARNING - ${libelle} : ${nom_depot} occupé à ${taux}% | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${libelle} : ${nombre} dépôt(s), plus rempli ${nom_depot} à ${taux}% | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (jobs, sessions, depots)"
        exit $UNKNOWN
        ;;
esac
