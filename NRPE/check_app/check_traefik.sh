#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_traefik.sh
# Description : Supervise un routeur Traefik par son API : routeurs et services
#               en erreur, serveurs de destination injoignables et certificats
#               ACME proches de l'expiration
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_traefik.sh -u <url_api> -m <routeurs|services|certificats|version>
#               [-f <regex>] [-A <fichier_acme>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-k] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

url=""
mode="routeurs"
filtre=""
fichier_acme=""
seuil_warning=""
seuil_critical=""
libelle="Traefik"
ignorer_certificat=0
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -u <url_api> -m <mode> [options]

  -u  URL de l'API Traefik, ex: http://127.0.0.1:8080 (obligatoire)
  -m  Mode :
        routeurs    routeurs en erreur ou désactivés (défaut)
        services    services dont des serveurs sont injoignables
        certificats certificats ACME proches de l'expiration, en jours
        version     version de Traefik en service
  -f  Ne considérer que les objets dont le nom correspond à cette regex
  -A  Fichier acme.json (mode certificats)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -k  Accepter un certificat non vérifiable
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

while getopts "u:m:f:A:w:c:l:t:kh" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        A) fichier_acme="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        k) ignorer_certificat=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
[[ "$mode" != "certificats" && -z "$url" ]] && { echo "UNKNOWN - URL de l'API manquante (-u)"; exit $UNKNOWN; }
url=${url%/}

arguments=(-s -S --max-time "$delai")
[[ $ignorer_certificat -eq 1 ]] && arguments+=(-k)

interroger() {
    curl "${arguments[@]}" "${url}$1" 2>/dev/null
}

case "$mode" in
    version)
        reponse=$(interroger "/api/version")
        if [[ -z "$reponse" ]] || ! echo "$reponse" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : API injoignable sur ${url}"
            exit $CRITICAL
        fi
        version=$(echo "$reponse" | jq -r '.Version // "inconnue"')
        echo "OK - ${libelle} : version ${version} | 'disponible'=1;;;0;1"
        exit $OK
        ;;

    routeurs|services)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=3
        point="/api/http/routers"
        [[ "$mode" == "services" ]] && point="/api/http/services"
        reponse=$(interroger "$point")
        if [[ -z "$reponse" ]] || ! echo "$reponse" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : API injoignable sur ${url}"
            exit $CRITICAL
        fi

        total=$(echo "$reponse" | jq -r --arg filtre "$filtre" '[.[] | select($filtre == "" or (.name | test($filtre)))] | length')
        [[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun objet ne correspond"; exit $UNKNOWN; }
        en_erreur=$(echo "$reponse" | jq -r --arg filtre "$filtre" '[.[] | select($filtre == "" or (.name | test($filtre))) | select(.status != "enabled")] | length')
        noms=$(echo "$reponse" | jq -r --arg filtre "$filtre" '[.[] | select($filtre == "" or (.name | test($filtre))) | select(.status != "enabled") | .name + "(" + (.status // "?") + ")"] | join(" ")' | cut -c1-150)

        # Un service dont des serveurs sont injoignables reste « enabled » : il faut lire l'état des serveurs
        injoignables=0
        if [[ "$mode" == "services" ]]; then
            injoignables=$(echo "$reponse" | jq -r --arg filtre "$filtre" '[.[] | select($filtre == "" or (.name | test($filtre))) | select(.serverStatus != null) | .serverStatus | to_entries[] | select(.value != "UP")] | length')
        fi

        perfdata="'objets_en_erreur'=${en_erreur};${seuil_warning};${seuil_critical};0 'objets'=${total};;;0"
        [[ "$mode" == "services" ]] && perfdata+=" 'serveurs_injoignables'=${injoignables:-0};;;0"

        if [[ "${injoignables:-0}" -gt 0 ]]; then
            echo "CRITICAL - ${libelle} : ${injoignables} serveur(s) de destination injoignable(s) sur ${total} service(s) | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ "$en_erreur" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${en_erreur}/${total} en erreur — ${noms} | ${perfdata}"; exit $CRITICAL
        elif [[ "$en_erreur" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${en_erreur}/${total} en erreur — ${noms} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} objet(s), tous actifs | ${perfdata}"
        exit $OK
        ;;

    certificats)
        [[ -z "$seuil_warning"  ]] && seuil_warning=21
        [[ -z "$seuil_critical" ]] && seuil_critical=7
        [[ -z "$fichier_acme" ]] && { echo "UNKNOWN - Fichier acme.json manquant (-A)"; exit $UNKNOWN; }
        [[ ! -r "$fichier_acme" ]] && { echo "UNKNOWN - ${libelle} : ${fichier_acme} illisible (droits root nécessaires)"; exit $UNKNOWN; }
        command -v openssl >/dev/null 2>&1 || { echo "UNKNOWN - openssl introuvable"; exit $UNKNOWN; }

        # acme.json stocke les certificats en base64, un par domaine
        certificats=$(jq -r '.. | .Certificates? // empty | .[]? | [(.domain.main // "?"), .certificate] | @tsv' "$fichier_acme" 2>/dev/null)
        [[ -z "$certificats" ]] && { echo "UNKNOWN - ${libelle} : aucun certificat trouvé dans ${fichier_acme}"; exit $UNKNOWN; }

        nombre=0; mini=99999; domaine_mini=""
        while IFS=$'\t' read -r domaine base64_certificat; do
            [[ -z "$base64_certificat" || "$base64_certificat" == "null" ]] && continue
            [[ -n "$filtre" && ! "$domaine" =~ $filtre ]] && continue
            fin=$(echo "$base64_certificat" | base64 -d 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
            [[ -z "$fin" ]] && continue
            horodatage=$(date -d "$fin" +%s 2>/dev/null)
            [[ -z "$horodatage" ]] && continue
            jours=$(( (horodatage - $(date +%s)) / 86400 ))
            nombre=$((nombre + 1))
            if [[ "$jours" -lt "$mini" ]]; then mini="$jours"; domaine_mini="$domaine"; fi
        done <<< "$certificats"

        [[ "$nombre" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun certificat exploitable"; exit $UNKNOWN; }
        perfdata="'jours_restants'=${mini};${seuil_warning};${seuil_critical};0 'certificats'=${nombre};;;0"

        # Let's Encrypt renouvelle à 30 jours : en dessous de 21, le renouvellement a échoué
        if [[ "$mini" -le "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${domaine_mini} expire dans ${mini} jour(s), sur ${nombre} certificat(s) | ${perfdata}"; exit $CRITICAL
        elif [[ "$mini" -le "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${domaine_mini} expire dans ${mini} jour(s), renouvellement ACME probablement en échec | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${nombre} certificat(s), le plus proche expire dans ${mini} jour(s) | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (routeurs, services, certificats, version)"
        exit $UNKNOWN
        ;;
esac
