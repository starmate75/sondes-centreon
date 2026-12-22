#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_demon.sh
# Description : Vérifie le démon Docker lui-même : services dockerd et
#               containerd actifs, temps de réponse de l'API (un démon figé
#               fait échouer toutes les autres sondes Docker par délai dépassé)
#               et avertissements remontés par docker info
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_docker_demon.sh [-w <ms>] [-c <ms>] [-E <regex_avertissements>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Avertissements de configuration du noyau, présents à vie sur bien des hôtes :
# ils n'ont pas leur place dans une alerte
readonly AVERTISSEMENTS_IGNORES='swap limit|bridge-nf-call|No blkio|cpu cfs|cgroup'

seuil_warning=2000
seuil_critical=10000
ignores="$AVERTISSEMENTS_IGNORES"
libelle="Démon Docker"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  Service docker ou containerd inactif, ou API muette : CRITICAL.
  Temps de réponse de docker info au-delà des seuils, ou avertissement du
  démon (pilote de stockage, API exposée sans TLS…) : WARNING.

  -w  Seuil warning du temps de réponse, en ms (défaut 2000)
  -c  Seuil critical, en ms (défaut 10000)
  -E  Regex des avertissements de docker info à ignorer (défaut : limites
      cgroup et réglages bridge du noyau)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Droits : groupe docker ou exécution via sudo.
AIDE
}

while getopts "w:c:E:l:t:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        E) ignores="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v docker >/dev/null 2>&1 || { echo "UNKNOWN - docker introuvable"; exit $UNKNOWN; }
command -v jq     >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

inactifs=""
if command -v systemctl >/dev/null 2>&1; then
    for service in docker containerd; do
        # containerd peut être embarqué dans dockerd (anciennes versions) : sans unité, rien à vérifier
        timeout 10 systemctl cat "${service}.service" >/dev/null 2>&1 || continue
        etat=$(timeout 10 systemctl is-active "$service" 2>/dev/null)
        [[ "$etat" != "active" ]] && inactifs+="${service}=${etat:-inconnu} "
    done
fi

debut=$(date +%s%N)
info=$(timeout "$delai" docker info --format '{{json .}}' 2>&1)
code=$?
fin=$(date +%s%N)
millisecondes=$(( (fin - debut) / 1000000 ))

if [[ $code -eq 124 ]]; then
    echo "CRITICAL - ${libelle} : API sans réponse en ${delai}s ${inactifs:+(${inactifs% })}| 'reponse'=${millisecondes}ms;${seuil_warning};${seuil_critical};0"; exit $CRITICAL
fi
if echo "$info" | grep -qi 'permission denied'; then
    echo "UNKNOWN - ${libelle} : socket Docker inaccessible (groupe docker ou sudo)"; exit $UNKNOWN
fi
if [[ $code -ne 0 ]] || ! echo "$info" | jq -e . >/dev/null 2>&1; then
    echo "CRITICAL - ${libelle} : démon injoignable ${inactifs:+(${inactifs% }) }: $(echo "$info" | head -1 | cut -c1-100)"; exit $CRITICAL
fi
[[ -n "$inactifs" ]] && { echo "CRITICAL - ${libelle} : ${inactifs% } | 'reponse'=${millisecondes}ms;${seuil_warning};${seuil_critical};0"; exit $CRITICAL; }

version=$(echo "$info" | jq -r '.ServerVersion // "?"')
pilote=$(echo "$info" | jq -r '.Driver // "?"')
en_marche=$(echo "$info" | jq -r '.ContainersRunning // 0')
arretes=$(echo "$info" | jq -r '.ContainersStopped // 0')
avertissements=$(echo "$info" | jq -r --arg ignores "$ignores" '[.Warnings[]? | select($ignores == "" or (test($ignores; "i") | not))
    | sub("^WARNING: "; "") | gsub("[|;\n]"; " ") | .[0:80]] | join(" / ")')
nb_avertissements=$(echo "$info" | jq -r --arg ignores "$ignores" '[.Warnings[]? | select($ignores == "" or (test($ignores; "i") | not))] | length')

perfdata="'reponse'=${millisecondes}ms;${seuil_warning};${seuil_critical};0 'conteneurs_en_marche'=${en_marche};;;0 'conteneurs_arretes'=${arretes};;;0 'avertissements'=${nb_avertissements};;;0"
detail="Docker ${version} (${pilote}), ${en_marche} conteneur(s) en marche, réponse en ${millisecondes} ms"
if [[ "$millisecondes" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${detail} | ${perfdata}"; exit $CRITICAL
elif [[ "$millisecondes" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${detail} | ${perfdata}"; exit $WARNING
elif [[ "$nb_avertissements" -gt 0 ]]; then
    echo "WARNING - ${libelle} : ${detail} / ${avertissements} | ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : ${detail} | ${perfdata}"
exit $OK
