#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_compose.sh
# Description : Compare des projets Docker Compose à leurs fichiers : services
#               déclarés sans conteneur ou arrêtés, et conteneurs dont la
#               configuration a dérivé (fichier modifié sans docker compose up)
# Date        : 2026-10-18
# Version     : 1.0
# Usage       : ./check_docker_compose.sh [-p <projet1,projet2>] [-E <regex_services>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

projets=""
exclusion=""
libelle="Docker Compose"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  Service déclaré sans conteneur, ou conteneur arrêté : CRITICAL.
  Conteneur dont l'empreinte de configuration diffère de celle que donnent les
  fichiers actuels (compose.yaml modifié sans docker compose up -d) : WARNING.
  Seuls les services des profils actifs par défaut sont attendus.

  -p  Projets à contrôler, séparés par des virgules (défaut : tous ceux que
      connaît le démon, arrêtés compris)
  -E  Exclure les services (projet/service) correspondant à cette regex, par
      exemple les tâches ponctuelles qui se terminent normalement
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes par projet (défaut 30)

Prérequis : docker compose v2, fichiers du projet lisibles ; groupe docker ou sudo.
AIDE
}

while getopts "p:E:l:t:h" opt; do
    case $opt in
        p) projets="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v docker >/dev/null 2>&1 || { echo "UNKNOWN - docker introuvable"; exit $UNKNOWN; }
command -v jq     >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

liste=$(timeout "$delai" docker compose ls -a --format json 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : démon Docker sans réponse en ${delai}s"; exit $CRITICAL; }
if [[ $code -ne 0 ]] || ! echo "$liste" | jq -e . >/dev/null 2>&1; then
    echo "UNKNOWN - ${libelle} : docker compose indisponible ($(echo "$liste" | head -1 | cut -c1-100))"; exit $UNKNOWN
fi

if [[ -z "$projets" ]]; then
    projets=$(echo "$liste" | jq -r '[.[].Name] | join(",")')
fi
[[ -z "$projets" ]] && { echo "OK - ${libelle} : aucun projet | 'services'=0;;;0"; exit $OK; }

critiques=""; derives=""; inconnus=""; nb_services=0; nb_projets=0
IFS=',' read -ra liste_projets <<< "$projets"
for projet in "${liste_projets[@]}"; do
    projet="${projet// /}"
    [[ -z "$projet" ]] && continue
    nb_projets=$((nb_projets + 1))
    fichiers=$(echo "$liste" | jq -r --arg p "$projet" '.[] | select(.Name == $p) | .ConfigFiles')
    if [[ -z "$fichiers" ]]; then
        critiques+="${projet}(projet_inconnu) "; continue
    fi

    options=(-p "$projet")
    IFS=',' read -ra liste_fichiers <<< "$fichiers"
    for fichier in "${liste_fichiers[@]}"; do options+=(-f "$fichier"); done
    # Même répertoire de projet que lors du up : les chemins relatifs et le .env en dépendent
    options+=(--project-directory "$(dirname "${liste_fichiers[0]}")")

    # Empreintes attendues ; les avertissements sur les variables non définies partent sur stderr
    attendues=$(timeout "$delai" docker compose "${options[@]}" config --hash '*' 2>/dev/null)
    if [[ -z "$attendues" ]]; then
        inconnus+="${projet}(fichiers_illisibles) "; continue
    fi

    reels=$(timeout "$delai" docker ps -a --filter "label=com.docker.compose.project=${projet}" \
            --format '{{.Label "com.docker.compose.service"}}|{{.State}}|{{.Label "com.docker.compose.config-hash"}}|{{.Label "com.docker.compose.oneoff"}}' 2>/dev/null)

    while read -r service empreinte; do
        [[ -z "$service" ]] && continue
        [[ -n "$exclusion" && "${projet}/${service}" =~ $exclusion ]] && continue
        nb_services=$((nb_services + 1))
        conteneurs=$(echo "$reels" | awk -F'|' -v s="$service" '$1 == s && $4 != "True"')
        if [[ -z "$conteneurs" ]]; then
            critiques+="${projet}/${service}(absent) "; continue
        fi
        arretes=$(echo "$conteneurs" | awk -F'|' '$2 != "running" { print $2 }' | sort -u | tr '\n' ',')
        if [[ -n "$arretes" ]]; then
            critiques+="${projet}/${service}(${arretes%,}) "
        elif echo "$conteneurs" | awk -F'|' -v h="$empreinte" '$3 != h { trouve = 1 } END { exit !trouve }'; then
            derives+="${projet}/${service}(derive) "
        fi
    done <<< "$attendues"
done

nb_critiques=$(echo "$critiques" | wc -w)
nb_derives=$(echo "$derives" | wc -w)
perfdata="'services_en_defaut'=${nb_critiques};;1;0 'services_derives'=${nb_derives};1;;0 'services'=${nb_services};;;0 'projets'=${nb_projets};;;0"
if [[ -n "$critiques" ]]; then
    echo "CRITICAL - ${libelle} : ${nb_critiques} service(s) arrêté(s) ou absent(s) : $(echo "${critiques}${derives}${inconnus}" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
elif [[ -n "$derives" ]]; then
    echo "WARNING - ${libelle} : ${nb_derives} service(s) dont la configuration a changé sans redéploiement (docker compose up -d) : $(echo "$derives" | cut -c1-120)| ${perfdata}"; exit $WARNING
elif [[ -n "$inconnus" ]]; then
    echo "UNKNOWN - ${libelle} : projet(s) non vérifiable(s) : $(echo "$inconnus" | cut -c1-150)| ${perfdata}"; exit $UNKNOWN
fi
echo "OK - ${libelle} : ${nb_services} service(s) sur ${nb_projets} projet(s), tous en marche et conformes à leurs fichiers | ${perfdata}"
exit $OK
