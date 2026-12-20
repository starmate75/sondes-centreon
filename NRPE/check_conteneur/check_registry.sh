#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_registry.sh
# Description : Surveille un registre d'images conteneur (Docker Registry v2 ou
#               Harbor) : disponibilité, nombre de dépôts, occupation du quota
#               et fraîcheur de la dernière image poussée
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_registry.sh -H <registre> -m <disponibilite|depots|quota|fraicheur>
#               [-u <utilisateur>] [-p <motdepasse>] [-P <projet>] [-d <depot>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-k] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
mode="disponibilite"
utilisateur=""
motdepasse=""
projet=""
depot=""
seuil_warning=""
seuil_critical=""
libelle=""
ignorer_certificat=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <registre> [options]

  -H  URL du registre, ex: https://registry.exemple.fr (obligatoire)
  -m  Mode :
        disponibilite  point d'entrée v2 accessible (défaut)
        depots         nombre de dépôts publiés
        quota          occupation du quota d'un projet Harbor, en pourcentage
        fraicheur      âge de la dernière image poussée sur un dépôt, en jours
  -u  Utilisateur
  -p  Mot de passe
  -P  Projet Harbor (mode quota)
  -d  Dépôt ciblé (mode fraicheur), ex: bibliotheque/nginx
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -k  Accepter un certificat non vérifiable
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "H:m:u:p:P:d:w:c:l:t:kh" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        p) motdepasse="$OPTARG" ;;
        P) projet="$OPTARG" ;;
        d) depot="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        k) ignorer_certificat=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$hote" ]] && { echo "UNKNOWN - Registre manquant (-H)"; exit $UNKNOWN; }
command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Registre"
hote=${hote%/}

arguments=(-s -S --max-time "$delai")
[[ $ignorer_certificat -eq 1 ]] && arguments+=(-k)
[[ -n "$utilisateur" ]] && arguments+=(-u "${utilisateur}:${motdepasse}")

case "$mode" in
    disponibilite)
        reponse=$(curl "${arguments[@]}" -o /dev/null -w '%{http_code} %{time_total}' "${hote}/v2/" 2>/dev/null)
        [[ -z "$reponse" ]] && { echo "CRITICAL - ${libelle} : ${hote} injoignable"; exit $CRITICAL; }
        code_http=${reponse%% *}
        temps=${reponse##* }
        perfdata="'temps_reponse'=${temps}s;;;0"

        # 401 prouve que le registre répond : il exige simplement une authentification
        if [[ "$code_http" == "200" || "$code_http" == "401" ]]; then
            echo "OK - ${libelle} : API v2 disponible (HTTP ${code_http}) en ${temps}s | ${perfdata}"
            exit $OK
        fi
        echo "CRITICAL - ${libelle} : API v2 en erreur (HTTP ${code_http}) | ${perfdata}"
        exit $CRITICAL
        ;;

    depots)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1000
        [[ -z "$seuil_critical" ]] && seuil_critical=5000
        reponse=$(curl "${arguments[@]}" "${hote}/v2/_catalog?n=10000" 2>/dev/null)
        if [[ -z "$reponse" ]] || ! echo "$reponse" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : catalogue illisible sur ${hote}"
            exit $CRITICAL
        fi
        nombre=$(echo "$reponse" | jq -r '.repositories | length // 0')
        perfdata="'depots'=${nombre};${seuil_warning};${seuil_critical};0"

        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre} dépôt(s) publiés | ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre} dépôt(s) publiés | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${nombre} dépôt(s) publiés | ${perfdata}"
        exit $OK
        ;;

    quota)
        [[ -z "$projet" ]] && { echo "UNKNOWN - Projet Harbor manquant (-P)"; exit $UNKNOWN; }
        [[ -z "$seuil_warning"  ]] && seuil_warning=80
        [[ -z "$seuil_critical" ]] && seuil_critical=90
        reponse=$(curl "${arguments[@]}" "${hote}/api/v2.0/quotas?reference=project" 2>/dev/null)
        if [[ -z "$reponse" ]] || ! echo "$reponse" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : API Harbor injoignable ou identifiants refusés"
            exit $CRITICAL
        fi
        ligne=$(echo "$reponse" | jq -r --arg projet "$projet" '[.[]? | select(.ref.name == $projet)] | first // empty')
        [[ -z "$ligne" ]] && { echo "UNKNOWN - ${libelle} : projet ${projet} introuvable"; exit $UNKNOWN; }

        utilise=$(echo "$ligne" | jq -r '.used.storage // 0')
        limite=$(echo "$ligne" | jq -r '.hard.storage // -1')
        if [[ "$limite" == "-1" ]]; then
            go=$(awk -v o="$utilise" 'BEGIN{ printf "%.2f", o/1073741824 }')
            echo "OK - ${libelle} : projet ${projet} sans quota, ${go} Go utilisés | 'taille'=${go}GB;;;0"
            exit $OK
        fi
        taux=$(awk -v u="$utilise" -v l="$limite" 'BEGIN{ printf "%.1f", u*100/l }')
        go=$(awk -v o="$utilise" 'BEGIN{ printf "%.2f", o/1073741824 }')
        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'taille'=${go}GB;;;0"

        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : projet ${projet} à ${taux}% de son quota (${go} Go) | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : projet ${projet} à ${taux}% de son quota (${go} Go) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : projet ${projet} à ${taux}% de son quota (${go} Go) | ${perfdata}"
        exit $OK
        ;;

    fraicheur)
        [[ -z "$depot" ]] && { echo "UNKNOWN - Dépôt manquant (-d)"; exit $UNKNOWN; }
        [[ -z "$seuil_warning"  ]] && seuil_warning=90
        [[ -z "$seuil_critical" ]] && seuil_critical=180
        etiquettes=$(curl "${arguments[@]}" "${hote}/v2/${depot}/tags/list" 2>/dev/null)
        if [[ -z "$etiquettes" ]] || ! echo "$etiquettes" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : dépôt ${depot} illisible"
            exit $CRITICAL
        fi
        derniere=$(echo "$etiquettes" | jq -r '.tags // [] | last // empty')
        [[ -z "$derniere" ]] && { echo "CRITICAL - ${libelle} : aucune image dans ${depot}"; exit $CRITICAL; }

        # La date de création se lit dans le manifeste v1 du registre
        manifeste=$(curl "${arguments[@]}" -H "Accept: application/vnd.docker.distribution.manifest.v1+json" \
                    "${hote}/v2/${depot}/manifests/${derniere}" 2>/dev/null)
        date_creation=$(echo "$manifeste" | jq -r '[.history[]?.v1Compatibility | fromjson? | .created] | max // empty' 2>/dev/null)
        [[ -z "$date_creation" ]] && { echo "UNKNOWN - ${libelle} : date de création introuvable pour ${depot}:${derniere}"; exit $UNKNOWN; }

        horodatage=$(date -d "$date_creation" +%s 2>/dev/null)
        [[ -z "$horodatage" ]] && { echo "UNKNOWN - ${libelle} : date illisible (${date_creation})"; exit $UNKNOWN; }
        jours=$(( ($(date +%s) - horodatage) / 86400 ))
        nombre=$(echo "$etiquettes" | jq -r '.tags | length // 0')
        perfdata="'age_jours'=${jours};${seuil_warning};${seuil_critical};0 'etiquettes'=${nombre};;;0"

        if [[ "$jours" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${depot}:${derniere} date de ${jours} jour(s) | ${perfdata}"; exit $CRITICAL
        elif [[ "$jours" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${depot}:${derniere} date de ${jours} jour(s) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${depot}:${derniere} date de ${jours} jour(s), ${nombre} étiquette(s) | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (disponibilite, depots, quota, fraicheur)"
        exit $UNKNOWN
        ;;
esac
