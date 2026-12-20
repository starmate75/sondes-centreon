#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_securite.sh
# Description : Audite l'isolation des conteneurs Docker en marche : mode
#               privilégié, socket Docker monté (équivaut à root sur l'hôte),
#               espaces de noms PID ou réseau de l'hôte, capacités sensibles,
#               et à titre indicatif les conteneurs exécutés en root
# Date        : 2026-10-18
# Version     : 1.0
# Usage       : ./check_docker_securite.sh [-E <regex_exclusion>] [-S <regex_images_socket>]
#               [-R] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Ces outils n'existent que pour piloter le démon : le socket est leur raison d'être
readonly IMAGES_SOCKET_DEFAUT='(^|/)(watchtower|portainer[^/:]*|traefik|cadvisor|docker-socket-proxy|dozzle)(:|@|$)'
# Capacités qui ouvrent l'hôte : montage, réseau de l'hôte, chargement de modules, ptrace
readonly CAPACITES_SENSIBLES='^(CAP_)?(SYS_ADMIN|NET_ADMIN|SYS_MODULE|SYS_PTRACE|SYS_RAWIO|DAC_READ_SEARCH|ALL)$'

exclusion=""
images_socket="$IMAGES_SOCKET_DEFAUT"
root_compte=0
libelle="Sécurité des conteneurs"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  Conteneur privilégié, ou montant le socket Docker sans être un outil dont
  c'est le rôle : CRITICAL (prendre la main sur le conteneur donne l'hôte).
  Espace de noms PID ou réseau de l'hôte, capacité sensible ajoutée : WARNING.
  Conteneurs exécutés en root : comptés dans la perfdata, alerte avec -R.

  -E  Exclure les conteneurs dont le nom correspond à cette regex
  -S  Regex des images autorisées à monter le socket Docker (défaut :
      watchtower, portainer, traefik, cadvisor, docker-socket-proxy, dozzle)
  -R  Alerter (WARNING) aussi sur les conteneurs exécutés en root
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Droits : groupe docker ou exécution via sudo.
AIDE
}

while getopts "E:S:Rl:t:h" opt; do
    case $opt in
        E) exclusion="$OPTARG" ;;
        S) images_socket="$OPTARG" ;;
        R) root_compte=1 ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v docker >/dev/null 2>&1 || { echo "UNKNOWN - docker introuvable"; exit $UNKNOWN; }
command -v jq     >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

identifiants=$(timeout "$delai" docker ps -q 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : démon Docker sans réponse en ${delai}s"; exit $CRITICAL; }
[[ $code -ne 0 ]] && { echo "UNKNOWN - ${libelle} : démon Docker inaccessible ($(echo "$identifiants" | head -1 | cut -c1-100))"; exit $UNKNOWN; }
[[ -z "$identifiants" ]] && { echo "OK - ${libelle} : aucun conteneur en marche | 'conteneurs'=0;;;0"; exit $OK; }

inspection=$(echo "$identifiants" | xargs timeout "$delai" docker inspect 2>/dev/null)
echo "$inspection" | jq -e . >/dev/null 2>&1 || { echo "UNKNOWN - ${libelle} : docker inspect illisible"; exit $UNKNOWN; }

# Une ligne par conteneur et par constat : niveau (C/W/R), conteneur, constat
constats=$(echo "$inspection" | jq -r --arg exclusion "$exclusion" --arg images "$images_socket" --arg capacites "$CAPACITES_SENSIBLES" '.[]
    | (.Name | ltrimstr("/")) as $nom
    | select($exclusion == "" or (($nom | test($exclusion)) | not))
    | (if .HostConfig.Privileged then ["C", $nom, "privilegie"] else empty end),
      (if ([.Mounts[]? | select(.Source == "/var/run/docker.sock" or .Source == "/run/docker.sock")] | length > 0)
          and ((.Config.Image | test($images)) | not)
       then ["C", $nom, "socket_docker"] else empty end),
      (if .HostConfig.PidMode == "host" then ["W", $nom, "pid_hote"] else empty end),
      (if .HostConfig.NetworkMode == "host" then ["W", $nom, "reseau_hote"] else empty end),
      ([.HostConfig.CapAdd[]? | select(test($capacites; "i"))] as $caps
       | if ($caps | length) > 0 then ["W", $nom, ($caps | join(",") | ascii_downcase)] else empty end),
      (if ((.Config.User // "") | test("^(|0|root)(:.*)?$")) then ["R", $nom, "root"] else empty end)
    | join(" ")')

total=$(echo "$inspection" | jq -r --arg exclusion "$exclusion" '[.[] | select($exclusion == "" or ((.Name | ltrimstr("/") | test($exclusion)) | not))] | length')
critiques=""; avertissements=""; en_root=""
while read -r niveau nom constat; do
    [[ -z "$niveau" ]] && continue
    case "$niveau" in
        C) critiques+="${nom}(${constat}) " ;;
        W) avertissements+="${nom}(${constat}) " ;;
        R) en_root+="${nom} " ;;
    esac
done <<< "$constats"
[[ "$root_compte" -eq 1 && -n "$en_root" ]] && avertissements+="$(for n in $en_root; do printf '%s(root) ' "$n"; done)"

nb_critiques=$(echo "$critiques" | wc -w)
nb_avertissements=$(echo "$avertissements" | wc -w)
nb_root=$(echo "$en_root" | wc -w)
perfdata="'isolation_rompue'=${nb_critiques};;1;0 'isolation_affaiblie'=${nb_avertissements};1;;0 'conteneurs_root'=${nb_root};;;0 'conteneurs'=${total};;;0"
if [[ -n "$critiques" ]]; then
    echo "CRITICAL - ${libelle} : ${nb_critiques} constat(s) donnant l'accès à l'hôte : $(echo "${critiques}${avertissements}" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
elif [[ -n "$avertissements" ]]; then
    echo "WARNING - ${libelle} : ${nb_avertissements} constat(s) d'isolation affaiblie : $(echo "$avertissements" | cut -c1-150)| ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : ${total} conteneur(s) isolés (${nb_root} exécuté(s) en root) | ${perfdata}"
exit $OK
