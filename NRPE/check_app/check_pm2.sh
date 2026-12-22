#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_pm2.sh
# Description : Supervise les applications Node.js gérées par PM2 : processus
#               arrêtés ou en erreur, redémarrages en boucle et mémoire
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_pm2.sh [-u <valeur>] [-f <n>] [-w <n>] [-c <n>]
#               [-m <n>] [-e <valeur>] [-x <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# PM2 relance indéfiniment une application qui plante au démarrage : vue de
# l'extérieur, elle est « online » une seconde sur deux. Seul son compteur de
# redémarrages le dit.
#
# Avec -u, autoriser le compte de supervision à lancer pm2 : centreon-engine
# ALL=(node) NOPASSWD: /usr/bin/pm2 jlist
#
# Contrôles :
#   - application en erreur (errored) → CRITICAL ; application arrêtée →
#     WARNING
#   - redémarrages d'une application sur la fenêtre ≥ -w / -c (défaut 1 / 5)
#   - application exigée (-e) absente ou pas en ligne → CRITICAL
#   - mémoire d'un processus ≥ -m Mo (facultatif) → WARNING
#   - aucune application → UNKNOWN (mauvais compte, ou liste jamais restaurée
#     au démarrage)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   PM2 lancé par le compte node :
#   ./check_pm2.sh -u node -e boutique,api
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_pm2]=/usr/lib/nagios/plugins/check_pm2.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

utilisateur=""
fenetre=15
redemarrages=1
redemarrages_critical=5
memoire=""
exigees=""
exclusion=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Compte qui lance PM2, par sudo (compte courant par défaut)
  -f  Fenêtre d'observation des redémarrages, en minutes (défaut 15)
  -w  Redémarrages d'une application sur la fenêtre avant WARNING (défaut 1)
  -c  Redémarrages d'une application sur la fenêtre avant CRITICAL (défaut 5)
  -m  Mémoire d'un processus avant WARNING, en Mo (facultatif)
  -e  Applications qui doivent être en ligne, séparées par des virgules
  -x  Expression régulière des applications à ignorer
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

while getopts "u:f:w:c:m:e:x:t:h" opt; do
    case $opt in
        u) utilisateur="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        w) redemarrages="$OPTARG" ;;
        c) redemarrages_critical="$OPTARG" ;;
        m) memoire="$OPTARG" ;;
        e) exigees="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in fenetre redemarrages redemarrages_critical memoire delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="PM2"
etat=$OK
problemes=()
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_pm2_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
premier_releve=""
[[ -s "$fichier_etat" ]] || premier_releve="premier relevé, hausses connues au prochain passage"

# Hausse d'un compteur sur les « fenetre » dernières minutes, rangée dans « hausse ».
# Comparer au seul passage précédent ferait retomber l'alerte dès le contrôle
# suivant, avant même qu'elle soit confirmée. Un compteur remis à zéro par un
# redémarrage repart de sa nouvelle valeur ; un compteur qui n'existait pas au
# passage précédent compte en entier
hausse_de() {
    hausse=$(awk -F"$SEP" -v cle="$1" -v valeur="$2" -v debut=$((maintenant - fenetre * 60)) '
        $2 == cle {
            if (vu && $1 >= debut) total += ($3 >= precedent) ? $3 - precedent : $3
            precedent = $3; vu = 1
        }
        END {
            if (vu) total += (valeur >= precedent) ? valeur - precedent : valeur
            else if (NR > 0) total = valeur
            printf "%.0f", total
        }' "$fichier_etat" 2>/dev/null)
    hausse=${hausse:-0}
    releves+=("${maintenant}${SEP}$1${SEP}$2")
}

# Conserve les relevés de la fenêtre, plus le dernier qui la précède
enregistrer() {
    local provisoire
    provisoire=$(mktemp "${fichier_etat}.XXXXXX" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : écriture impossible dans $(dirname "$fichier_etat")"; exit $UNKNOWN; }
    {
        awk -F"$SEP" -v debut=$((maintenant - fenetre * 60)) '
            $1 >= debut { if ($2 in ancien) { print ancien[$2]; delete ancien[$2] } print; next }
            $1 >= debut - 604800 { ancien[$2] = $0 }
            END { for (c in ancien) print ancien[c] }' "$fichier_etat" 2>/dev/null
        (( ${#releves[@]} > 0 )) && printf '%s\n' "${releves[@]}"
    } | sort -t "$SEP" -k1,1n > "$provisoire"
    mv -f "$provisoire" "$fichier_etat"
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
}

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
}

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets (emoji) sont retirés : la base Centreon
# en utf8mb3 refuserait la sortie entière
conclure() {
    local -a noms=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1${premier_releve:+ (${premier_releve})}" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

commande=(timeout "$delai")
[[ -n "$utilisateur" ]] && commande+=(sudo -n -H -u "$utilisateur")
outil=$(command -v pm2) || { echo "UNKNOWN - ${prefixe} : pm2 introuvable dans le PATH"; exit $UNKNOWN; }
# PM2 peut écrire des avertissements avant la ligne JSON
sortie=$("${commande[@]}" "$outil" jlist 2>&1)
donnees=$(grep -E '^\[(\{|\])' <<< "$sortie" | tail -1)
jq -e 'type == "array"' <<< "$donnees" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : liste illisible ($(head -1 <<< "$sortie" | tr '|' '/' | cut -c1-140))"; exit $UNKNOWN; }
total=0; en_ligne=0; redemarres=0; memoire_totale=0; presentes=" "
while IFS="$SEP" read -r nom numero statut relances octets_utilises; do
    [[ -z "$nom" ]] && continue
    [[ "$statut" == "online" ]] && presentes+="${nom} "
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); memoire_totale=$((memoire_totale + octets_utilises))
    case $statut in
        online) en_ligne=$((en_ligne + 1)) ;;
        errored) signaler $CRITICAL "${nom} en erreur, abandonnée par PM2" ;;
        stopped|stopping) signaler $WARNING "${nom} arrêtée" ;;
        *) signaler $WARNING "${nom} ${statut}" ;;
    esac
    hausse_de "${nom}_${numero}" "$relances"
    redemarres=$((redemarres + hausse))
    comparer "$hausse" "$redemarrages" "$redemarrages_critical" "${nom} redémarrée ${hausse} fois en ${fenetre} min"
    [[ -n "$memoire" ]] && comparer "$((octets_utilises / 1048576))" "$memoire" "" "${nom} occupe $((octets_utilises / 1048576)) Mo"
done < <(jq -r '.[] | select(.pm2_env.pmx_module != true) | [.name, .pm_id, .pm2_env.status, .pm2_env.restart_time // 0, .monit.memory // 0] | map(tostring) | join("\u001f")' <<< "$donnees")
enregistrer
IFS=',' read -r -a liste <<< "$exigees"
for nom in "${liste[@]}"; do
    [[ "$presentes" == *" ${nom} "* ]] || signaler $CRITICAL "${nom} absente ou pas en ligne"
done
(( total == 0 && etat == OK )) && { echo "UNKNOWN - ${prefixe} : aucune application gérée par ce compte"; exit $UNKNOWN; }
mesure processus_en_ligne "$en_ligne"
mesure redemarrages "$redemarres" "" "$redemarrages" "$redemarrages_critical"
mesure memoire "$memoire_totale" B
conclure "${en_ligne} processus en ligne, $(octets "$memoire_totale") de mémoire, ${redemarres} redémarrage(s) en ${fenetre} min"
