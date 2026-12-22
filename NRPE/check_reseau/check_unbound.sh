#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_unbound.sh
# Description : Mesure un résolveur Unbound : réponses en échec, requêtes
#               abandonnées faute de place, cache et temps de résolution
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_unbound.sh [-w <n>] [-c <n>] [-l <n>] [-m <n>] [-f <n>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand Unbound ne joint plus l'extérieur, les noms en cache répondent encore
# et tout semble marcher, pour certains sites, pendant quelques heures. La part
# de SERVFAIL le dit tout de suite. Elle n'est comptée qu'avec «
# extended-statistics: yes » dans la configuration.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - service muet → CRITICAL
#   - part de SERVFAIL ≥ -w / -c % sur -f minutes (défaut 5 / 20), à partir de
#     -m requêtes
#   - requêtes jetées, liste des demandes pleine → WARNING
#   - temps moyen de résolution hors cache ≥ -l ms (défaut 500) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Résolveur d'une petite structure :
#   ./check_unbound.sh -m 20 -f 60
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_unbound]=/usr/bin/sudo /usr/lib/nagios/plugins/check_unbound.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

seuil_warning=5
seuil_critical=20
latence=500
minimum=50
fenetre=15
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Réponses SERVFAIL avant WARNING, en % des requêtes (défaut 5)
  -c  Réponses SERVFAIL avant CRITICAL, en % des requêtes (défaut 20)
  -l  Temps moyen de résolution avant WARNING, en ms (défaut 500)
  -m  Nombre de requêtes sur la période en dessous duquel les parts ne sont pas
      jugées (défaut 50)
  -f  Période examinée, en minutes (défaut 15)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "w:c:l:m:f:t:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) latence="$OPTARG" ;;
        m) minimum="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical latence minimum fenetre delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v unbound-control >/dev/null 2>&1 || { echo "UNKNOWN - unbound-control introuvable"; exit $UNKNOWN; }

prefixe="Unbound"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_unbound_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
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

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
}

# Lance une commande et range sa sortie dans la variable nommée $1. Un échec
# termine la sonde en UNKNOWN, sauf code retour prévu dans codes_admis
executer() {
    local contenu_lu
    contenu_lu=$(timeout "$delai" "${@:2}" 2>"$journal_erreurs" </dev/null)
    code_retour=$?
    (( code_retour == 124 )) && { echo "UNKNOWN - ${prefixe} : $2 sans réponse en ${delai} s"; exit $UNKNOWN; }
    if [[ ! "$code_retour" =~ ^(${codes_admis:-0})$ ]]; then
        contenu_lu=$(grep -v '^ *$' "$journal_erreurs" | tail -1)
        [[ -z "$contenu_lu" ]] && contenu_lu="code retour ${code_retour}"
        echo "UNKNOWN - ${prefixe} : $2 a échoué ($(tr '|' '/' <<< "$contenu_lu" | cut -c1-160))"
        exit $UNKNOWN
    fi
    printf -v "$1" '%s' "$contenu_lu"
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING. Les CRITICAL passent en tête de la sortie, qui
# n'affiche que les dix premiers problèmes
signaler() {
    local -a gravites=(0 1 3 2)
    (( gravites[$1] > gravites[etat] )) && etat=$1
    if (( $1 == CRITICAL )); then
        problemes=("${problemes[@]:0:critiques_vus}" "$2" "${problemes[@]:critiques_vus}")
        critiques_vus=$((critiques_vus + 1))
    else
        problemes+=("$2")
    fi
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

exiger_root
codes_admis="[0-9]+"
executer brut unbound-control stats_noreset
if (( code_retour != 0 )); then
    raison=$(grep -v '^ *$' "$journal_erreurs" | tail -n 1); raison=${raison:-$(tail -n 1 <<< "$brut")}
    [[ "$raison" == *"ermission denied"* || "$raison" == *"control-enable"* ]] && { echo "UNKNOWN - ${prefixe} : unbound-control refusé (${raison:0:120})"; exit $UNKNOWN; }
    echo "CRITICAL - ${prefixe} : service muet (${raison:0:140})"; exit $CRITICAL
fi
valeur() { awk -F= -v c="$1" '$1 == c { print $2; t = 1 } END { exit !t }' <<< "$brut"; }
requetes=$(valeur total.num.queries) || { echo "UNKNOWN - ${prefixe} : compteurs absents de la réponse"; exit $UNKNOWN; }
hausse_de requetes "$requetes"; requetes=$hausse
hausse_de cache "$(valeur total.num.cachehits || echo 0)"; trouvees=$hausse
hausse_de debordements "$(valeur total.requestlist.exceeded || echo 0)"; jetees=$hausse
etendues=1; echecs=$(valeur num.answer.rcode.SERVFAIL) || { echecs=0; valeur num.query.type.A >/dev/null || etendues=0; }
hausse_de echecs "$echecs"; echecs=$hausse
enregistrer
latence_ms=$(LC_ALL=C awk -v s="$(valeur total.recursion.time.avg || echo 0)" 'BEGIN { printf "%.0f", s * 1000 }')
part=0; cache=0; (( requetes > 0 )) && { part=$((echecs * 100 / requetes)); cache=$((trouvees * 100 / requetes)); }
(( requetes >= ${minimum%.*} )) && comparer "$part" "$seuil_warning" "$seuil_critical" "${part} % de réponses en échec (SERVFAIL) en ${fenetre} min"
(( jetees > 0 )) && signaler $WARNING "${jetees} requête(s) jetée(s) en ${fenetre} min, liste des demandes pleine"
comparer "$latence_ms" "$latence" "" "résolution en ${latence_ms} ms en moyenne"
mesure requetes "$requetes"
mesure cache_utile "$cache" "%"
(( etendues == 1 )) && mesure reponses_en_echec "$part" "%" "$seuil_warning" "$seuil_critical"
mesure requetes_jetees "$jetees"
mesure resolution "$latence_ms" "ms" "$latence"
conclure "${requetes} requête(s) en ${fenetre} min, ${cache} % servies par le cache, résolution en ${latence_ms} ms$( (( etendues == 0 )) && echo ", échecs non comptés (extended-statistics absent)")"
