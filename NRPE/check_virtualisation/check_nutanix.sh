#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nutanix.sh
# Description : Supervise un cluster Nutanix via l'API Prism v2 : alertes
#               critiques actives, état des hôtes et des disques, occupation du
#               pool de stockage et résilience du cluster
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_nutanix.sh -H <prism> -u <utilisateur> -p <motdepasse>
#               -m <alertes|hotes|stockage|resilience> [-P <port>] [-w <warn>]
#               [-c <crit>] [-l <libelle>] [-k] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
port=9440
utilisateur=""
motdepasse=""
mode=""
seuil_warning=""
seuil_critical=""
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
Usage: $(basename "$0") -H <prism> -u <utilisateur> -p <motdepasse> -m <mode> [options]

  -H  Adresse de Prism Element (obligatoire)
  -u  Utilisateur (obligatoire)
  -p  Mot de passe (obligatoire)
  -m  Mode (obligatoire) :
        alertes    alertes critiques non acquittées
        hotes      hôtes du cluster injoignables
        stockage   occupation du pool de stockage, en pourcentage
        resilience capacité du cluster à survivre à une panne de nœud
  -P  Port de Prism (défaut 9440)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -k  Accepter un certificat non vérifiable (courant sur Prism)
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "H:P:u:p:m:w:c:l:t:kh" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        P) port="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        p) motdepasse="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        k) ignorer_certificat=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$hote"        ]] && { echo "UNKNOWN - Prism manquant (-H)";        exit $UNKNOWN; }
[[ -z "$utilisateur" ]] && { echo "UNKNOWN - Utilisateur manquant (-u)";  exit $UNKNOWN; }
[[ -z "$motdepasse"  ]] && { echo "UNKNOWN - Mot de passe manquant (-p)"; exit $UNKNOWN; }
[[ -z "$mode"        ]] && { echo "UNKNOWN - Mode manquant (-m)";         exit $UNKNOWN; }
command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Nutanix"

arguments=(-s -S --max-time "$delai" -H "Accept: application/json")
[[ $ignorer_certificat -eq 1 ]] && arguments+=(-k)

# Interroge l'API Prism v2
interroger() {
    curl "${arguments[@]}" --config <(option_curl user "${utilisateur}:${motdepasse}") "https://${hote}:${port}/PrismGateway/services/rest/v2.0$1" 2>/dev/null
}

verifier() {
    local reponse="$1"
    if [[ -z "$reponse" ]] || ! echo "$reponse" | jq -e . >/dev/null 2>&1; then
        echo "CRITICAL - ${libelle} : Prism injoignable ou identifiants refusés sur ${hote}"
        exit $CRITICAL
    fi
    if [[ "$mode" != "resilience" ]] && ! echo "$reponse" | jq -e '.entities | type == "array"' >/dev/null 2>&1; then
        echo "UNKNOWN - ${libelle} : réponse inattendue de Prism ($(echo "$reponse" | jq -r '.message? // "champ entities absent"' 2>/dev/null | head -1 | cut -c1-120))"
        exit $UNKNOWN
    fi
}

case "$mode" in
    alertes)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        reponse=$(interroger "/alerts?resolved=false&acknowledged=false")
        verifier "$reponse"

        critiques=$(echo "$reponse" | jq -r '[.entities[]? | select(.severity == "kCritical")] | length' 2>/dev/null)
        avertissements=$(echo "$reponse" | jq -r '[.entities[]? | select(.severity == "kWarning")] | length' 2>/dev/null)
        resume=$(echo "$reponse" | jq -r '[.entities[]? | select(.severity == "kCritical") | .alert_title // .alert_type_uuid] | join(" / ")' 2>/dev/null | cut -c1-150)

        perfdata="'alertes_critiques'=${critiques:-0};${seuil_warning};${seuil_critical};0 'alertes_avertissement'=${avertissements:-0};;;0"
        if [[ "${critiques:-0}" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${critiques} alerte(s) critique(s) : ${resume} | ${perfdata}"; exit $CRITICAL
        elif [[ "${critiques:-0}" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${critiques} alerte(s) critique(s) : ${resume} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : aucune alerte critique, ${avertissements:-0} avertissement(s) | ${perfdata}"
        exit $OK
        ;;

    hotes)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        reponse=$(interroger "/hosts")
        verifier "$reponse"

        total=$(echo "$reponse" | jq -r '.entities | length' 2>/dev/null)
        [[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun hôte retourné"; exit $UNKNOWN; }
        injoignables=$(echo "$reponse" | jq -r '[.entities[]? | select(.state != "NORMAL")] | length' 2>/dev/null)
        noms=$(echo "$reponse" | jq -r '[.entities[]? | select(.state != "NORMAL") | .name + "(" + .state + ")"] | join(" ")' 2>/dev/null | cut -c1-150)

        perfdata="'hotes_anormaux'=${injoignables:-0};${seuil_warning};${seuil_critical};0 'hotes'=${total:-0};;;0"
        if [[ "${injoignables:-0}" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${injoignables}/${total} hôte(s) hors état normal : ${noms} | ${perfdata}"; exit $CRITICAL
        elif [[ "${injoignables:-0}" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${injoignables}/${total} hôte(s) hors état normal : ${noms} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} hôte(s), tous en état normal | ${perfdata}"
        exit $OK
        ;;

    stockage)
        [[ -z "$seuil_warning"  ]] && seuil_warning=80
        [[ -z "$seuil_critical" ]] && seuil_critical=90
        reponse=$(interroger "/storage_pools")
        verifier "$reponse"

        ligne=$(echo "$reponse" | jq -r '[.entities[]? |
            { nom: .name,
              taux: ((.usage_stats["storage.usage_bytes"] // 0 | tonumber)
                     / ((.usage_stats["storage.capacity_bytes"] // 1 | tonumber)) * 100) }]
            | sort_by(.taux) | last // empty' 2>/dev/null)
        [[ -z "$ligne" ]] && { echo "UNKNOWN - ${libelle} : aucun pool de stockage retourné"; exit $UNKNOWN; }

        nom_pool=$(echo "$ligne" | jq -r '.nom')
        taux=$(echo "$ligne" | jq -r '.taux' | awk '{ printf "%.1f", $1 }')
        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100"

        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : pool ${nom_pool} occupé à ${taux}% | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : pool ${nom_pool} occupé à ${taux}% | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : pool ${nom_pool} occupé à ${taux}% | ${perfdata}"
        exit $OK
        ;;

    resilience)
        reponse=$(interroger "/cluster")
        verifier "$reponse"

        etat=$(echo "$reponse" | jq -r '.cluster_redundancy_state.current_redundancy_factor // empty' 2>/dev/null)
        souhaite=$(echo "$reponse" | jq -r '.cluster_redundancy_state.desired_redundancy_factor // empty' 2>/dev/null)
        nom_cluster=$(echo "$reponse" | jq -r '.name // "?"')
        [[ -z "$etat" ]] && { echo "UNKNOWN - ${libelle} : état de résilience illisible"; exit $UNKNOWN; }

        perfdata="'facteur_redondance'=${etat};;;0 'facteur_souhaite'=${souhaite:-0};;;0"
        # Un facteur courant inférieur au souhaité signifie qu'une panne de plus est fatale
        if [[ "$etat" -lt "${souhaite:-$etat}" ]]; then
            echo "CRITICAL - ${libelle} ${nom_cluster} : redondance dégradée (${etat} au lieu de ${souhaite}) | ${perfdata}"
            exit $CRITICAL
        fi
        echo "OK - ${libelle} ${nom_cluster} : redondance ${etat} conforme | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (alertes, hotes, stockage, resilience)"
        exit $UNKNOWN
        ;;
esac
