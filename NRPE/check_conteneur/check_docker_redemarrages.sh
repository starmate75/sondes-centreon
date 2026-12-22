#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_redemarrages.sh
# Description : Détecte les conteneurs Docker qui plantent : arrêts en erreur
#               et tués faute de mémoire (OOM) dans une fenêtre récente,
#               conteneurs bloqués en boucle de redémarrage
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_docker_redemarrages.sh [-F <minutes>] [-E <regex_exclusion>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

fenetre=60
exclusion=""
seuil_warning=1
seuil_critical=3
libelle="Conteneurs Docker"
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  Lit le journal d'événements du démon sur la fenêtre : RestartCount se remet à
  zéro à chaque recréation du conteneur (mise à jour d'image, compose up) et
  ne dit pas quand les plantages ont eu lieu.

  -F  Fenêtre en minutes (défaut 60)
  -E  Exclure les conteneurs dont le nom correspond à cette regex
  -w  Seuil warning : arrêts en erreur d'un même conteneur dans la fenêtre (défaut 1)
  -c  Seuil critical : arrêts en erreur d'un même conteneur (défaut 3)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 20)

Un arrêt demandé (docker stop, restart, compose down) ou propre (sortie 0) n'est
pas compté ; un conteneur tué faute de mémoire ou en état Restarting est toujours signalé.
Droits : groupe docker ou exécution via sudo.
AIDE
}

while getopts "F:E:w:c:l:t:h" opt; do
    case $opt in
        F) fenetre="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v docker >/dev/null 2>&1 || { echo "UNKNOWN - docker introuvable"; exit $UNKNOWN; }
[[ "$fenetre" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Fenêtre invalide (-F) : ${fenetre}"; exit $UNKNOWN; }

# --until borne la lecture : sans lui, docker events attend les événements futurs
evenements=$(timeout "$delai" docker events --since "${fenetre}m" --until 0s \
             --filter type=container --filter event=kill --filter event=die --filter event=oom \
             --format '{{.Action}} {{.Actor.Attributes.name}} {{.Actor.Attributes.exitCode}}' 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : démon Docker sans réponse en ${delai}s"; exit $CRITICAL; }
if echo "$evenements" | grep -qiE 'permission denied|cannot connect'; then
    echo "UNKNOWN - ${libelle} : démon Docker inaccessible ($(echo "$evenements" | head -1 | cut -c1-100))"; exit $UNKNOWN
fi
[[ $code -ne 0 ]] && { echo "UNKNOWN - ${libelle} : docker events a échoué ($(echo "$evenements" | tail -1 | tr '|' '/' | cut -c1-100))"; exit $UNKNOWN; }

# Arrêts en erreur et OOM par conteneur. Un arrêt précédé d'un kill est demandé
# (docker stop, restart, compose down) : le code 137 d'un processus qui ignore
# SIGTERM et se fait tuer au bout du délai de grâce n'est pas un plantage
bilan=$(echo "$evenements" | awk -v exclusion="$exclusion" '
    NF >= 2 && (exclusion == "" || $2 !~ exclusion) {
        if ($1 == "kill") { demande[$2] = 1 }
        else if ($1 == "oom") { oom[$2]++; vus[$2] = 1 }
        else if ($1 == "die") {
            if (!demande[$2] && $3 != "0" && $3 != "143") { erreurs[$2]++; vus[$2] = 1 }
            demande[$2] = 0
        }
    }
    END { for (n in vus) printf "%s %d %d\n", n, erreurs[n] + 0, oom[n] + 0 }')

# Boucle en cours : le démon relance le conteneur sans qu'il tienne
en_boucle=$(timeout "$delai" docker ps -a --filter status=restarting --format '{{.Names}}' 2>/dev/null \
            | { if [[ -n "$exclusion" ]]; then grep -vE "$exclusion"; else cat; fi; } | tr '\n' ' ')

critiques=""; avertissements=""; total_erreurs=0; total_oom=0
while read -r nom erreurs oom; do
    [[ -z "$nom" ]] && continue
    total_erreurs=$((total_erreurs + erreurs)); total_oom=$((total_oom + oom))
    etiquette="${nom}(${erreurs}_arrets_en_erreur"
    [[ "$oom" -gt 0 ]] && etiquette+=",${oom}_oom"
    etiquette+=")"
    if [[ "$erreurs" -ge "$seuil_critical" ]]; then critiques+="${etiquette} "
    elif [[ "$erreurs" -ge "$seuil_warning" || "$oom" -gt 0 ]]; then avertissements+="${etiquette} "; fi
done <<< "$bilan"
for nom in $en_boucle; do
    [[ "$critiques" == *"${nom}("* ]] || critiques+="${nom}(restarting) "
done

perfdata="'arrets_en_erreur'=${total_erreurs};;;0 'oom'=${total_oom};;;0 'en_boucle'=$(echo "$en_boucle" | wc -w);;1;0"
if [[ -n "$critiques" ]]; then
    echo "CRITICAL - ${libelle} : plantage(s) répété(s) depuis ${fenetre} min : $(echo "${critiques}${avertissements}" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
elif [[ -n "$avertissements" ]]; then
    echo "WARNING - ${libelle} : plantage(s) depuis ${fenetre} min : $(echo "$avertissements" | cut -c1-150)| ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : aucun plantage depuis ${fenetre} min | ${perfdata}"
exit $OK
