#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_integrite_site_web.sh
# Description : Détecte un défacement : compare l'empreinte SHA-256 d'une page
#               web et de toutes les ressources du même site qu'elle référence
#               (CSS, JS, images, PDF...) à une référence approuvée.
# Date        : 2026-12-22
# Version     : 1.3
# MODIF 1.2   : approbation et vérification en parallèle (-p, 4 par défaut) :
#               un site entier (450 pages) passait de 140 s à moins du délai
#               de 60 s de Centreon
# Usage       : ./check_integrite_site_web.sh -u <url> [-r <url>]... [-x <regex>]...
#                 [-b <repertoire>] [-t <timeout>] [-p <paralleles>] [-A]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Approuver l'état actuel du site (première fois, puis après chaque mise à
#   jour légitime) — à lancer sous l'utilisateur qui exécute la sonde :
#   sudo -u centreon-engine ./check_integrite_site_web.sh -u https://exemple.fr/ -x 'hero-(-[a-z0-9-]+|[a-z0-9-]+-(1600|2560))' -A
#
#   Vérification :
#   ./check_integrite_site_web.sh -u https://exemple.fr/ -x 'hero-(-[a-z0-9-]+|[a-z0-9-]+-(1600|2560))'
#
#   -x : partie variable de la page, neutralisée avant le calcul d'empreinte
#        (ici le fond du hero : numéroté et tiré au hasard, ou nommé
#        d'après le calendrier liturgique — hero-toussaint, hero--christ-roi, hero-noel-28-1600 ; le tiret est admis dans le nom). Les ressources dont l'URL
#        correspond sont exclues de la vérification.
#   -r : ressource supplémentaire non référencée par la page.
#
#   Site statique entier (l'accueil lie toutes ses pages, 450 éléments) :
#   ./check_integrite_site_web.sh -u https://exemple.fr/ -p 8
#   -p : téléchargements simultanés (4 par défaut) ; rester
#        sous la dizaine sur un hébergement mutualisé, qui sature au-delà.
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon (le 3e argument, vide, garde -p à 4) :
#   $USER1$/check_integrite_site_web.sh -u '$ARG1$' -x '$ARG2$' -p '$ARG3$'
#   Arguments du service : !https://exemple.fr/!!8
#
#   En cas d'alerte, le contenu modifié est conservé dans <repertoire>/preuves/.
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')

url_page=""
repertoire_reference="/var/lib/centreon-engine/integrite_web"
delai=15
paralleles=4
approuver=0
ressources_supplementaires=()
regex_normalisation=()
readonly AGENT="Centreon-integrite-web/1.0"

usage() {
    echo "Usage: $(basename "$0") -u <url> [-r <url>]... [-x <regex>]... [-b <repertoire>] [-t <timeout>] [-p <paralleles>] [-A]"
}

while getopts ":u:r:x:b:t:p:Ah" opt; do
    case $opt in
        u) url_page="$OPTARG" ;;
        r) ressources_supplementaires+=("$OPTARG") ;;
        x) [[ -n "$OPTARG" ]] && regex_normalisation+=("$OPTARG") ;;
        b) repertoire_reference="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        p) [[ -n "$OPTARG" ]] && paralleles="$OPTARG" ;;
        A) approuver=1 ;;
        h) usage; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; usage; exit $UNKNOWN ;;
    esac
done

[[ -z "$url_page" ]] && { echo "UNKNOWN - URL manquante (-u)"; exit $UNKNOWN; }
[[ "$paralleles" =~ ^[1-9][0-9]?$ ]] || { echo "UNKNOWN - -p attend un entier de 1 à 99"; exit $UNKNOWN; }
[[ "$url_page" =~ ^(https?)://([^/]+) ]] || { echo "UNKNOWN - URL invalide : $url_page"; exit $UNKNOWN; }
schema="${BASH_REMATCH[1]}"
origine="${BASH_REMATCH[1]}://${BASH_REMATCH[2]}"
hote_site="${BASH_REMATCH[2]}"
[[ "$url_page" == "$origine" ]] && url_page="${origine}/"
base_relative="${url_page%/*}/"

nom_site="${url_page#*://}"
fichier_reference="${repertoire_reference}/$(printf '%s' "${nom_site%/}" | tr -c 'A-Za-z0-9._-' '_').sha256"
repertoire_preuves="${repertoire_reference}/preuves"

repertoire_travail=$(mktemp -d 2>/dev/null) || { echo "UNKNOWN - Impossible de créer un répertoire temporaire"; exit $UNKNOWN; }
trap 'rm -rf "$repertoire_travail"' EXIT

# Les regex passent par l'environnement : awk -v interpréterait les antislashs
export REGEX_NORMALISATION
REGEX_NORMALISATION=$(printf '%s\x1f' "${regex_normalisation[@]}")
REGEX_NORMALISATION="${REGEX_NORMALISATION%$'\x1f'}"

# Neutralise les parties variables de la page (stdin → stdout)
normaliser() {
    awk 'BEGIN { n = split(ENVIRON["REGEX_NORMALISATION"], re, "\037") }
         { for (i = 1; i <= n; i++) if (re[i] != "") gsub(re[i], "<normalise>"); print }'
}

# Vrai si l'URL correspond à l'une des regex de normalisation
est_variable() {
    local motif
    for motif in "${regex_normalisation[@]}"; do
        [[ "$1" =~ $motif ]] && return 0
    done
    return 1
}

# Télécharge une URL sans suivre les redirections ; affiche "code|cible_redirection"
telecharger() {
    curl -sS --compressed --max-time "$delai" -A "$AGENT" -H 'Cache-Control: no-cache' \
         -o "$2" -w '%{http_code}|%{redirect_url}' "$1" 2>/dev/null || true
}

# Convertit une référence href/src en URL absolue du même site (rien si externe)
resoudre_url() {
    local ref="${1//&amp;/&}"
    ref="${ref%%#*}"
    [[ -z "$ref" || "$ref" =~ ^(mailto|tel|javascript|data): ]] && return
    [[ "$ref" == //* ]] && ref="${schema}:${ref}"
    if [[ "$ref" =~ ^https?:// ]]; then
        [[ "$ref" =~ ^https?://${hote_site}(/|$) ]] && echo "$ref"
    elif [[ "$ref" == /* ]]; then
        echo "${origine}${ref}"
    elif [[ ! "$ref" =~ ^[a-zA-Z][a-zA-Z0-9+.-]*: ]]; then
        echo "${base_relative}${ref}"
    fi
}

# Empreinte d'un fichier téléchargé ; seule la page est normalisée
empreinte() {
    if [[ "$2" == "page" ]]; then
        normaliser < "$1" | sha256sum | cut -d' ' -f1
    else
        sha256sum "$1" | cut -d' ' -f1
    fi
}

# Libellé court d'une URL pour l'affichage
libelle() {
    [[ "$1" == "$url_page" ]] && { echo "page"; return; }
    echo "${1#"$origine"/}"
}

# =============================================================================
# Mode approbation : construit la référence à partir de l'état actuel du site
# =============================================================================
if (( approuver )); then
    mkdir -p "$repertoire_reference" 2>/dev/null || { echo "UNKNOWN - Impossible de créer $repertoire_reference"; exit $UNKNOWN; }
    resultat=$(telecharger "$url_page" "$repertoire_travail/page")
    [[ "${resultat%%|*}" == "200" ]] || { echo "UNKNOWN - Page inaccessible (HTTP ${resultat%%|*} ${resultat#*|}), référence non modifiée"; exit $UNKNOWN; }

    mapfile -t urls < <(
        {
            grep -oiE "(href|src)=(\"[^\"]*\"|'[^']*')" "$repertoire_travail/page" | sed -E "s/^[^=]+=.(.*).$/\1/" \
                | while IFS= read -r ref; do resoudre_url "$ref"; done
            printf '%s\n' "${ressources_supplementaires[@]}"
        } | grep -v '^$' | grep -vxF "$url_page" | sort -u
    )

    fichier_temp="${fichier_reference}.tmp"
    {
        echo "# Référence approuvée le $(date '+%Y-%m-%d %H:%M:%S') pour ${url_page}"
        echo "$(empreinte "$repertoire_travail/page" page) ${url_page}"
    } > "$fichier_temp"

    # Empreinte d'une ressource dans <dossier>/resultat : « E <empreinte> » ou « X <échec> »
    approuver_element() {
        local dossier="$1" url="$2" resultat
        mkdir -p "$dossier"
        resultat=$(telecharger "$url" "$dossier/ressource")
        if [[ "${resultat%%|*}" == "200" ]]; then
            echo "E $(empreinte "$dossier/ressource" ressource)" > "$dossier/resultat"
        else
            echo "X $(libelle "$url") (HTTP ${resultat%%|*})" > "$dossier/resultat"
        fi
        rm -f "$dossier/ressource"
    }

    # Même parallélisme et même attente par PID qu'en vérification (cf. plus bas)
    retenues=()
    taches=()
    for url in "${urls[@]}"; do
        est_variable "$url" && continue
        retenues+=("$url")
        if (( ${#taches[@]} >= paralleles )); then
            wait -n "${taches[@]}" 2>/dev/null || true
            en_cours=()
            for pid in "${taches[@]}"; do
                kill -0 "$pid" 2>/dev/null && en_cours+=("$pid")
            done
            taches=("${en_cours[@]}")
        fi
        approuver_element "$repertoire_travail/a${#retenues[@]}" "$url" &
        taches+=("$!")
    done
    (( ${#taches[@]} > 0 )) && wait "${taches[@]}" 2>/dev/null

    nb=0
    echecs=()
    for (( i = 1; i <= ${#retenues[@]}; i++ )); do
        ligne=""
        [[ -r "$repertoire_travail/a${i}/resultat" ]] && ligne=$(< "$repertoire_travail/a${i}/resultat")
        case "$ligne" in
            E\ *) echo "${ligne#E } ${retenues[i - 1]}" >> "$fichier_temp"; nb=$((nb + 1)) ;;
            X\ *) echecs+=("${ligne#X }") ;;
            *)    echecs+=("$(libelle "${retenues[i - 1]}") (non téléchargée)") ;;
        esac
    done

    if (( ${#echecs[@]} > 0 )); then
        rm -f "$fichier_temp"
        echo "UNKNOWN - Référence non modifiée : ${#echecs[@]} ressource(s) inaccessible(s)"
        printf '%s\n' "${echecs[@]}"
        exit $UNKNOWN
    fi
    mv -f "$fichier_temp" "$fichier_reference"
    echo "OK - Référence approuvée : page + ${nb} ressources → ${fichier_reference}"
    tail -n +2 "$fichier_reference" | cut -d' ' -f2- | while IFS= read -r url; do echo "  $(libelle "$url")"; done
    exit $OK
fi

# =============================================================================
# Mode vérification
# =============================================================================
[[ -r "$fichier_reference" ]] || { echo "UNKNOWN - Aucune référence pour ${url_page} : lancer la sonde avec -A pour approuver l'état actuel"; exit $UNKNOWN; }
date_reference=$(head -1 "$fichier_reference" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8}')

debut=$(date +%s.%N)
nb_total=0
alteres=()
injoignables=()

# Vérifie un élément ; écrit dans <dossier>/resultat : vide si conforme,
# sinon « A <message> » (altéré) ou « I <message> » (injoignable)
verifier_element() {
    local dossier="$1" empreinte_attendue="$2" url="$3"
    local type="ressource" nom resultat code cible empreinte_obtenue preuve
    [[ "$url" == "$url_page" ]] && type="page"
    nom=$(libelle "$url")
    mkdir -p "$dossier"
    resultat=$(telecharger "$url" "$dossier/contenu")
    code="${resultat%%|*}"
    cible="${resultat#*|}"
    case "$code" in
        200)
            empreinte_obtenue=$(empreinte "$dossier/contenu" "$type")
            if [[ "$empreinte_obtenue" != "$empreinte_attendue" ]]; then
                echo "A ${nom} : contenu modifié (${empreinte_attendue:0:12} → ${empreinte_obtenue:0:12})" > "$dossier/resultat"
                preuve="${repertoire_preuves}/$(printf '%s' "$nom" | tr -c 'A-Za-z0-9._-' '_')_${empreinte_obtenue:0:12}"
                if mkdir -p "$repertoire_preuves" 2>/dev/null && ! ls "${preuve}"_* >/dev/null 2>&1; then
                    cp "$dossier/contenu" "${preuve}_$(date +%Y%m%d_%H%M%S)" 2>/dev/null || true
                fi
            fi
            ;;
        3??)    echo "A ${nom} : redirigé (HTTP ${code}) vers ${cible:-?}" > "$dossier/resultat" ;;
        4??)    echo "A ${nom} : disparu (HTTP ${code})" > "$dossier/resultat" ;;
        *)      echo "I ${nom} : injoignable (HTTP ${code:-000})" > "$dossier/resultat" ;;
    esac
    rm -f "$dossier/contenu"
}

# Attente par PID seulement : un « wait » nu attendrait aussi la substitution
# de processus du filtre d'emojis, qui ne se termine qu'avec le script
taches=()
while read -r empreinte_attendue url; do
    [[ -z "$empreinte_attendue" || "$empreinte_attendue" == \#* ]] && continue
    nb_total=$((nb_total + 1))
    if (( ${#taches[@]} >= paralleles )); then
        wait -n "${taches[@]}" 2>/dev/null || true
        en_cours=()
        for pid in "${taches[@]}"; do
            kill -0 "$pid" 2>/dev/null && en_cours+=("$pid")
        done
        taches=("${en_cours[@]}")
    fi
    verifier_element "$repertoire_travail/e${nb_total}" "$empreinte_attendue" "$url" &
    taches+=("$!")
done < "$fichier_reference"
(( ${#taches[@]} > 0 )) && wait "${taches[@]}" 2>/dev/null
(( nb_total == 0 )) && { echo "UNKNOWN - Référence vide pour ${url_page} : la réapprouver avec -A"; exit $UNKNOWN; }

# Lecture dans l'ordre de la référence, pour un message stable d'un contrôle à l'autre
for (( i = 1; i <= nb_total; i++ )); do
    ligne=""
    [[ -r "$repertoire_travail/e${i}/resultat" ]] && ligne=$(< "$repertoire_travail/e${i}/resultat")
    case "$ligne" in
        A\ *) alteres+=("${ligne#A }") ;;
        I\ *) injoignables+=("${ligne#I }") ;;
        "")
            # Élément sans dossier : le sous-shell n'a pas tourné, on ne conclut pas
            [[ -d "$repertoire_travail/e${i}" ]] || injoignables+=("élément ${i} : non vérifié")
            ;;
    esac
done

duree=$(awk -v d="$debut" -v f="$(date +%s.%N)" 'BEGIN { printf "%.2f", f - d }')
nb_alteres=${#alteres[@]}
nb_injoignables=${#injoignables[@]}
perfdata="'ressources'=${nb_total};;;0 'alterees'=${nb_alteres};;0;0 'injoignables'=${nb_injoignables};;;0 'duree'=${duree}s;;;0"

if (( nb_alteres > 0 )); then
    noms=$(printf '%s\n' "${alteres[@]}" | cut -d' ' -f1 | paste -sd, | sed 's/,/, /g')
    echo "CRITICAL - Défacement possible sur ${url_page} : ${nb_alteres}/${nb_total} élément(s) altéré(s) (${noms}) | ${perfdata}"
    printf '%s\n' "${alteres[@]}" "${injoignables[@]}"
    exit $CRITICAL
elif (( nb_injoignables > 0 )); then
    echo "UNKNOWN - ${nb_injoignables}/${nb_total} élément(s) injoignable(s) sur ${url_page}, intégrité non vérifiable | ${perfdata}"
    printf '%s\n' "${injoignables[@]}"
    exit $UNKNOWN
fi
echo "OK - ${url_page} conforme à la référence du ${date_reference:-?} (${nb_total} éléments vérifiés) | ${perfdata}"
exit $OK
