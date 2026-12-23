#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_prometheus_alertes.sh
# Description : Remonte dans Centreon les alertes calculées par une pile
#               Prometheus (règles de Prometheus, ou Alertmanager une fois
#               silences et inhibitions appliqués), selon leur sévérité, et les
#               cibles de collecte injoignables
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_prometheus_alertes.sh -u <url> [-m <alertes|alertmanager|cibles>]
#               [-E <regex_exclusion>] [-a <auth>] [-k] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Watchdog tire en permanence (preuve de vie de la chaîne d'alerte) et InfoInhibitor
# ne sert qu'à inhiber les alertes de sévérité info
readonly EXCLUSION_DEFAUT='^(Watchdog|InfoInhibitor)$'

url=""
mode="alertes"
exclusion="$EXCLUSION_DEFAUT"
authentification=""
ignorer_certificat=0
seuil_warning=1
seuil_critical=3
libelle="Alertes Prometheus"
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -u <url> [options]

  -u  URL de base : Prometheus (ex. http://prometheus:9090) ou Alertmanager
      (ex. http://alertmanager:9093) selon le mode (obligatoire)
  -m  Mode :
        alertes      alertes à l'état firing dans Prometheus : sévérité
                     critical → CRITICAL, warning → WARNING, autres ignorées (défaut)
        alertmanager alertes actives de l'Alertmanager, hors alertes en silence
                     ou inhibées : ce que les destinataires reçoivent vraiment
        cibles       cibles de collecte injoignables (up = 0) : leurs alertes
                     ne peuvent plus se déclencher
  -E  Exclure les alertes dont le nom correspond à cette regex
      (défaut ^(Watchdog|InfoInhibitor)$)
  -a  Authentification : basic:utilisateur:motdepasse | bearer:jeton
  -k  Accepter un certificat non vérifiable
  -w  Seuil warning du mode cibles, en nombre de cibles (défaut 1)
  -c  Seuil critical du mode cibles (défaut 3)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 10)

Le détail de chaque alerte (étiquettes, résumé) part dans la sortie longue.
Prérequis : curl et jq.
AIDE
}

while getopts "u:m:E:a:w:c:l:t:kh" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        a) authentification="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        k) ignorer_certificat=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$url" ]] && { echo "UNKNOWN - URL manquante (-u)"; exit $UNKNOWN; }
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }
command -v jq   >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

arguments=(-s -S --max-time "$delai")
[[ $ignorer_certificat -eq 1 ]] && arguments+=(-k)
# Options de curl portant un secret : lues par --config, absentes de la liste des processus
options_secretes=""
option_curl() {
    local valeur=${2//\\/\\\\}
    options_secretes+="$1 = \"${valeur//\"/\\\"}\""$'\n'
}

case "$authentification" in
    basic:*)  option_curl user "${authentification#basic:}" ;;
    bearer:*) option_curl header "Authorization: Bearer ${authentification#bearer:}" ;;
    "")       ;;
    *)        echo "UNKNOWN - Format d'authentification invalide (-a)"; exit $UNKNOWN ;;
esac

# Interroge une route de l'API et vérifie que la réponse est du JSON
interroger() {
    local reponse
    reponse=$(curl "${arguments[@]}" --config <(printf '%s' "$options_secretes") "${url%/}$1" 2>&1)
    if [[ $? -ne 0 ]] || ! echo "$reponse" | jq -e . >/dev/null 2>&1; then
        echo "CRITICAL - ${libelle} : ${url} injoignable ($(echo "$reponse" | head -1 | cut -c1-100))"
        return 1
    fi
    echo "$reponse"
}

case "$mode" in
    alertes|alertmanager)
        if [[ "$mode" == "alertes" ]]; then
            reponse=$(interroger "/api/v1/alerts") || { echo "$reponse"; exit $CRITICAL; }
            controle='.status == "success" and (.data.alerts | type == "array")'
            filtre='.data.alerts[]? | select(.state == "firing")'
        else
            reponse=$(interroger "/api/v2/alerts?active=true&silenced=false&inhibited=false") || { echo "$reponse"; exit $CRITICAL; }
            controle='type == "array"'
            filtre='.[]?'
        fi
        echo "$reponse" | jq -e "$controle" >/dev/null 2>&1 || { echo "UNKNOWN - ${libelle} : réponse inattendue de ${url} ($(echo "$reponse" | jq -r '.error? // .message? // "format non reconnu"' 2>/dev/null | head -1 | cut -c1-100))"; exit $UNKNOWN; }
        # Les caractères hors plan de base (emoji) sont retirés : la base Centreon en
        # utf8mb3 refuserait la sortie entière
        lignes=$(echo "$reponse" | jq -r --arg exclusion "$exclusion" --arg sep "$SEP" "
            [${filtre} | select(\$exclusion == \"\" or ((.labels.alertname // \"\" | test(\$exclusion)) | not))]
            | .[] | [ (.labels.severity // \"none\" | ascii_downcase),
                      (.labels.alertname // \"?\"),
                      ([.labels.namespace, .labels.pod, .labels.instance, .labels.job] | map(select(. != null)) | first // \"\"),
                      ((.annotations.summary // .annotations.description // \"\") | gsub(\"[\\n|;]\"; \" \")
                       | explode | map(select(. < 65536)) | implode) ]
            | join(\$sep)")

        critiques=""; avertissements=""; detail_long=""; ignorees=0
        while IFS="$SEP" read -r severite nom cible resume; do
            [[ -z "$nom" ]] && continue
            etiquette="${nom}${cible:+(${cible})}"
            case "$severite" in
                critical|critique|page) critiques+="${etiquette} " ;;
                warning|avertissement)  avertissements+="${etiquette} " ;;
                *) ignorees=$((ignorees + 1)); continue ;;
            esac
            detail_long+="${severite} ${etiquette} : ${resume}"$'\n'
        done <<< "$lignes"

        nb_critiques=$(echo "$critiques" | wc -w)
        nb_avertissements=$(echo "$avertissements" | wc -w)
        perfdata="'alertes_critical'=${nb_critiques};;1;0 'alertes_warning'=${nb_avertissements};1;;0 'alertes_autres'=${ignorees};;;0"
        if [[ "$nb_critiques" -gt 0 ]]; then
            echo "CRITICAL - ${libelle} : ${nb_critiques} critique(s), ${nb_avertissements} avertissement(s) : $(echo "${critiques}${avertissements}" | cut -c1-150)| ${perfdata}"
            printf '%s' "$detail_long"; exit $CRITICAL
        elif [[ "$nb_avertissements" -gt 0 ]]; then
            echo "WARNING - ${libelle} : ${nb_avertissements} avertissement(s) : $(echo "$avertissements" | cut -c1-150)| ${perfdata}"
            printf '%s' "$detail_long"; exit $WARNING
        fi
        echo "OK - ${libelle} : aucune alerte critical ni warning en cours | ${perfdata}"
        exit $OK
        ;;

    cibles)
        reponse=$(interroger "/api/v1/targets?state=active") || { echo "$reponse"; exit $CRITICAL; }
        total=$(echo "$reponse" | jq -r '[.data.activeTargets[]?] | length')
        [[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucune cible active publiée par ${url}"; exit $UNKNOWN; }
        en_panne=$(echo "$reponse" | jq -r '[.data.activeTargets[]? | select(.health != "up")
            | (.labels.job // "?") + "/" + (.labels.instance // .scrapeUrl // "?")] | join(" ")')
        nombre=$(echo "$en_panne" | wc -w)
        perfdata="'cibles_injoignables'=${nombre};${seuil_warning};${seuil_critical};0 'cibles'=${total};;;0"
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} cible(s) injoignable(s) : $(echo "$en_panne" | cut -c1-150) | ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre}/${total} cible(s) injoignable(s) : $(echo "$en_panne" | cut -c1-150) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} cible(s) collectée(s) | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (alertes, alertmanager, cibles)"
        exit $UNKNOWN
        ;;
esac
