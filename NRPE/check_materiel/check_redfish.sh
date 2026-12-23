#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_redfish.sh
# Description : Interroge un contrôleur d'administration matérielle par l'API
#               Redfish (Dell iDRAC, HPE iLO, Lenovo XCC, Supermicro) : santé
#               globale, alimentations, ventilateurs, températures, disques et
#               journal. Équivalent NRPE de check_baie_snmp, sans SNMP
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_redfish.sh -H <bmc> -u <utilisateur> -p <motdepasse>
#               -m <sante|alimentations|ventilateurs|temperature|disques|journal>
#               [-S <systeme>] [-w <warn>] [-c <crit>] [-l <libelle>] [-k]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
utilisateur=""
motdepasse=""
mode=""
systeme="1"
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
Usage: $(basename "$0") -H <bmc> -u <utilisateur> -p <motdepasse> -m <mode> [options]

  -H  Adresse du contrôleur iDRAC / iLO / XCC (obligatoire)
  -u  Utilisateur (obligatoire)
  -p  Mot de passe (obligatoire)
  -m  Mode (obligatoire) :
        sante         état de santé global du système et de ses sous-ensembles
        alimentations alimentations en défaut et redondance
        ventilateurs  ventilateurs en défaut, vitesse minimale relevée
        temperature   température maximale relevée, en °C
        disques       disques en défaut vus par le contrôleur de stockage
        journal       entrées critiques du journal matériel
  -S  Identifiant du système Redfish (défaut 1)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -k  Accepter un certificat non vérifiable (habituel sur un BMC)
  -t  Délai maximum en secondes (défaut 30)

Aucune dépendance SNMP : tout passe par l'API REST du contrôleur.
AIDE
}

while getopts "H:u:p:m:S:w:c:l:t:kh" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        p) motdepasse="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        S) systeme="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        k) ignorer_certificat=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$hote"        ]] && { echo "UNKNOWN - Contrôleur manquant (-H)";   exit $UNKNOWN; }
[[ -z "$utilisateur" ]] && { echo "UNKNOWN - Utilisateur manquant (-u)";  exit $UNKNOWN; }
[[ -z "$motdepasse"  ]] && { echo "UNKNOWN - Mot de passe manquant (-p)"; exit $UNKNOWN; }
[[ -z "$mode"        ]] && { echo "UNKNOWN - Mode manquant (-m)";         exit $UNKNOWN; }
command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Redfish ${hote}"

arguments=(-s -S --max-time "$delai" -H "Accept: application/json")
[[ $ignorer_certificat -eq 1 ]] && arguments+=(-k)

interroger() {
    curl "${arguments[@]}" --config <(option_curl user "${utilisateur}:${motdepasse}") "https://${hote}$1" 2>/dev/null
}

verifier() {
    local reponse="$1"
    if [[ -z "$reponse" ]] || ! echo "$reponse" | jq -e . >/dev/null 2>&1; then
        echo "CRITICAL - ${libelle} : contrôleur injoignable ou identifiants refusés"
        exit $CRITICAL
    fi
    if [[ "$(echo "$reponse" | jq -r '.error."@Message.ExtendedInfo"[0].Message // empty' 2>/dev/null)" != "" ]]; then
        echo "CRITICAL - ${libelle} : $(echo "$reponse" | jq -r '.error."@Message.ExtendedInfo"[0].Message' | cut -c1-140)"
        exit $CRITICAL
    fi
}

# Redfish exprime la santé par Status.Health : OK, Warning, Critical
etat_vers_code() {
    case "$1" in
        OK)       echo 0 ;;
        Warning)  echo 1 ;;
        Critical) echo 2 ;;
        *)        echo 3 ;;
    esac
}

case "$mode" in
    sante)
        reponse=$(interroger "/redfish/v1/Systems/${systeme}"); verifier "$reponse"
        sante=$(echo "$reponse" | jq -r '.Status.HealthRollup // .Status.Health // "Inconnu"')
        alimentation=$(echo "$reponse" | jq -r '.PowerState // "?"')
        modele=$(echo "$reponse" | jq -r '.Model // "?"')
        code=$(etat_vers_code "$sante")
        perfdata="'sante'=${code};;;0;3"

        case "$code" in
            0) echo "OK - ${libelle} : ${modele} sain, alimentation ${alimentation} | ${perfdata}"; exit $OK ;;
            1) echo "WARNING - ${libelle} : ${modele} en état ${sante} | ${perfdata}"; exit $WARNING ;;
            2) echo "CRITICAL - ${libelle} : ${modele} en état ${sante} | ${perfdata}"; exit $CRITICAL ;;
            *) echo "UNKNOWN - ${libelle} : santé non publiée par le contrôleur"; exit $UNKNOWN ;;
        esac
        ;;

    alimentations|ventilateurs|temperature)
        if [[ "$mode" == "temperature" || "$mode" == "ventilateurs" ]]; then
            reponse=$(interroger "/redfish/v1/Chassis/${systeme}/Thermal")
        else
            reponse=$(interroger "/redfish/v1/Chassis/${systeme}/Power")
        fi
        verifier "$reponse"

        case "$mode" in
            alimentations)
                [[ -z "$seuil_warning"  ]] && seuil_warning=1
                [[ -z "$seuil_critical" ]] && seuil_critical=1
                total=$(echo "$reponse" | jq -r '[.PowerSupplies[]?] | length')
                [[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucune alimentation publiée"; exit $UNKNOWN; }
                en_defaut=$(echo "$reponse" | jq -r '[.PowerSupplies[]? | select((.Status.Health // "OK") != "OK")] | length')
                noms=$(echo "$reponse" | jq -r '[.PowerSupplies[]? | select((.Status.Health // "OK") != "OK") | (.Name // "?") + "(" + (.Status.Health // "?") + ")"] | join(" ")' | cut -c1-140)
                perfdata="'alimentations_en_defaut'=${en_defaut};${seuil_warning};${seuil_critical};0 'alimentations'=${total};;;0"

                if [[ "$en_defaut" -ge "$seuil_critical" ]]; then
                    echo "CRITICAL - ${libelle} : ${en_defaut}/${total} alimentation(s) en défaut : ${noms} | ${perfdata}"; exit $CRITICAL
                elif [[ "$en_defaut" -ge "$seuil_warning" ]]; then
                    echo "WARNING - ${libelle} : ${en_defaut}/${total} alimentation(s) en défaut : ${noms} | ${perfdata}"; exit $WARNING
                fi
                echo "OK - ${libelle} : ${total} alimentation(s), toutes saines | ${perfdata}"
                exit $OK
                ;;

            ventilateurs)
                [[ -z "$seuil_warning"  ]] && seuil_warning=1
                [[ -z "$seuil_critical" ]] && seuil_critical=1
                total=$(echo "$reponse" | jq -r '[.Fans[]?] | length')
                [[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun ventilateur publié"; exit $UNKNOWN; }
                en_defaut=$(echo "$reponse" | jq -r '[.Fans[]? | select((.Status.Health // "OK") != "OK")] | length')
                noms=$(echo "$reponse" | jq -r '[.Fans[]? | select((.Status.Health // "OK") != "OK") | (.Name // .FanName // "?")] | join(" ")' | cut -c1-140)
                vitesse_min=$(echo "$reponse" | jq -r '[.Fans[]? | .Reading // .ReadingRPM // empty] | min // 0')
                perfdata="'ventilateurs_en_defaut'=${en_defaut};${seuil_warning};${seuil_critical};0 'ventilateurs'=${total};;;0 'vitesse_min'=${vitesse_min};;;0"

                if [[ "$en_defaut" -ge "$seuil_critical" ]]; then
                    echo "CRITICAL - ${libelle} : ${en_defaut}/${total} ventilateur(s) en défaut : ${noms} | ${perfdata}"; exit $CRITICAL
                elif [[ "$en_defaut" -ge "$seuil_warning" ]]; then
                    echo "WARNING - ${libelle} : ${en_defaut}/${total} ventilateur(s) en défaut : ${noms} | ${perfdata}"; exit $WARNING
                fi
                echo "OK - ${libelle} : ${total} ventilateur(s) sains, ${vitesse_min} au plus lent | ${perfdata}"
                exit $OK
                ;;

            temperature)
                [[ -z "$seuil_warning"  ]] && seuil_warning=70
                [[ -z "$seuil_critical" ]] && seuil_critical=85
                nombre=$(echo "$reponse" | jq -r '[.Temperatures[]? | select(.ReadingCelsius != null)] | length')
                [[ "${nombre:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun capteur de température publié"; exit $UNKNOWN; }
                pire=$(echo "$reponse" | jq -r '[.Temperatures[]? | select(.ReadingCelsius != null)] | max_by(.ReadingCelsius)')
                maximum=$(echo "$pire" | jq -r '.ReadingCelsius')
                nom_max=$(echo "$pire" | jq -r '.Name // "?"')
                perfdata="'temperature'=${maximum};${seuil_warning};${seuil_critical};0 'capteurs'=${nombre};;;0"

                if awk -v v="$maximum" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
                    echo "CRITICAL - ${libelle} : ${maximum}°C sur ${nom_max} | ${perfdata}"; exit $CRITICAL
                elif awk -v v="$maximum" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
                    echo "WARNING - ${libelle} : ${maximum}°C sur ${nom_max} | ${perfdata}"; exit $WARNING
                fi
                echo "OK - ${libelle} : ${maximum}°C au plus chaud (${nom_max}), ${nombre} capteur(s) | ${perfdata}"
                exit $OK
                ;;
        esac
        ;;

    disques)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        reponse=$(interroger "/redfish/v1/Systems/${systeme}/Storage"); verifier "$reponse"
        controleurs=$(echo "$reponse" | jq -r '.Members[]?."@odata.id" // empty')
        [[ -z "$controleurs" ]] && { echo "UNKNOWN - ${libelle} : aucun contrôleur de stockage publié"; exit $UNKNOWN; }

        total=0; en_defaut=0; noms=""; non_lus=0
        while IFS= read -r chemin; do
            [[ -z "$chemin" ]] && continue
            detail=$(interroger "$chemin")
            # Le contrôleur ne donne en général que le lien de chaque disque : l'état se lit à cette adresse
            disques=$(echo "$detail" | jq -r '.Drives[]? | select(.Status == null) | ."@odata.id" // empty' 2>/dev/null)
            if [[ -n "$disques" ]]; then
                detail='{"Drives":['
                while IFS= read -r lien; do
                    (( SECONDS > 45 )) && { non_lus=$((non_lus + 1)); continue; }
                    disque=$(interroger "$lien")
                    if ! echo "$disque" | jq -e '.Status' >/dev/null 2>&1; then non_lus=$((non_lus + 1)); continue; fi
                    [[ "$detail" == *'[' ]] || detail+=','
                    detail+="$disque"
                done <<< "$disques"
                detail+=']}'
            fi
            while IFS=$'\t' read -r nom sante; do
                [[ -z "$nom" ]] && continue
                total=$((total + 1))
                if [[ "$sante" != "OK" && -n "$sante" && "$sante" != "null" ]]; then
                    en_defaut=$((en_defaut + 1)); noms+="${nom}(${sante}) "
                fi
            done <<< "$(echo "$detail" | jq -r '.Drives[]? | [(.Name // ."@odata.id" // "?"), (.Status.Health // "OK")] | @tsv' 2>/dev/null)"
        done <<< "$controleurs"

        [[ "$non_lus" -gt 0 && "$en_defaut" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : état illisible pour ${non_lus} disque(s), ${total} autre(s) sain(s)"; exit $UNKNOWN; }
        [[ "$total" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun disque publié par les contrôleurs"; exit $UNKNOWN; }
        perfdata="'disques_en_defaut'=${en_defaut};${seuil_warning};${seuil_critical};0 'disques'=${total};;;0"

        if [[ "$en_defaut" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${en_defaut}/${total} disque(s) en défaut : $(echo "$noms" | cut -c1-140)| ${perfdata}"; exit $CRITICAL
        elif [[ "$en_defaut" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${en_defaut}/${total} disque(s) en défaut : $(echo "$noms" | cut -c1-140)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} disque(s), aucun en défaut | ${perfdata}"
        exit $OK
        ;;

    journal)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=5
        reponse=$(interroger "/redfish/v1/Systems/${systeme}/LogServices/Sel/Entries")
        if [[ -z "$reponse" ]] || ! echo "$reponse" | jq -e . >/dev/null 2>&1; then
            reponse=$(interroger "/redfish/v1/Managers/${systeme}/LogServices/Log/Entries")
        fi
        verifier "$reponse"
        echo "$reponse" | jq -e '.Members | type == "array"' >/dev/null 2>&1 || { echo "UNKNOWN - ${libelle} : journal absent de la réponse du contrôleur"; exit $UNKNOWN; }

        total=$(echo "$reponse" | jq -r '[.Members[]?] | length')
        critiques=$(echo "$reponse" | jq -r '[.Members[]? | select(.Severity == "Critical")] | length')
        derniere=$(echo "$reponse" | jq -r '[.Members[]? | select(.Severity == "Critical")] | last | .Message // empty' | cut -c1-140)
        perfdata="'entrees_critiques'=${critiques:-0};${seuil_warning};${seuil_critical};0 'entrees'=${total:-0};;;0"

        if [[ "${critiques:-0}" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${critiques} entrée(s) critique(s) au journal - ${derniere} | ${perfdata}"; exit $CRITICAL
        elif [[ "${critiques:-0}" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${critiques} entrée(s) critique(s) au journal - ${derniere} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} entrée(s) au journal, aucune critique | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (sante, alimentations, ventilateurs, temperature, disques, journal)"
        exit $UNKNOWN
        ;;
esac
