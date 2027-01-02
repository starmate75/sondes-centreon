#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : ajout_massif_hotes.sh
# Description : Crée dans Centreon les hôtes d'un fichier CSV, leur applique le
#               modèle de leur type et les répartit sur les pollers. À lancer
#               sur le serveur central. L'import peut être rejoué : un hôte déjà
#               présent n'est pas recréé, son modèle lui est réappliqué.
# Version     : 1.2
# Usage       : ./ajout_massif_hotes.sh [-f <fichier_csv>] [-n] [-h]
# CSV         : nom;ip;type (# en tête de ligne = commentaire)
# Compte      : CLAPI_LOGIN et CLAPI_MOT_DE_PASSE, à remplir ci-dessous
# =============================================================================
set -uo pipefail
IFS=$'\n\t'

# ── À adapter à votre plateforme ──────────────────────────────────────────────

# Compte Centreon autorisé à utiliser CLAPI
readonly CLAPI_LOGIN=''
readonly CLAPI_MOT_DE_PASSE=''

readonly CLAPI="/usr/share/centreon/bin/centreon"

# Les hôtes sont répartis à tour de rôle, dans cet ordre
readonly POLLERS=("Poller-01" "Poller-02" "Poller-03")

# Type du CSV → modèle d'hôte
declare -rA MODELES=(
    [LINUX]="Serveur-Linux"
    [WINDOWS]="Serveur-Windows"
    [RESEAU]="Equipement-Reseau"
)

# Type du CSV → groupe d'hôtes (facultatif)
declare -rA GROUPES=(
    [LINUX]="Linux"
    [WINDOWS]="Windows"
    [RESEAU]="Reseau"
)

# ── Variables ─────────────────────────────────────────────────────────────────

fichier_csv="hotes.csv"
simulation=0
rang=0
crees=0
existants=0
echecs=0
ignores=0
declare -A pollers_touches=()

# ── Fonctions ─────────────────────────────────────────────────────────────────

# Affiche l'aide et sort
afficher_aide() {
    cat <<AIDE
Usage : ${0##*/} [-f <fichier_csv>] [-n] [-h]

  -f  Fichier CSV à importer (défaut : ${fichier_csv})
  -n  Simulation : contrôle le CSV et montre la répartition, sans rien créer
  -h  Afficher cette aide

Format : nom;ip;type (types connus : $(printf '%s\n' "${!MODELES[@]}" | sort | paste -sd' '))
AIDE
    exit 0
}

# Affiche une erreur et arrête l'import
echouer() {
    echo "ERREUR : $*" >&2
    exit 1
}

# Retire les espaces de bord et le retour chariot des CSV enregistrés sous Windows
nettoyer() {
    local champ="${1//$'\r'/}"
    champ="${champ#"${champ%%[![:space:]]*}"}"
    printf '%s' "${champ%"${champ##*[![:space:]]}"}"
}

# Vrai si $1 est une adresse IPv4, chaque octet entre 0 et 255
ip_valide() {
    local octet
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for octet in "${BASH_REMATCH[@]:1}"; do
        (( 10#$octet <= 255 )) || return 1
    done
}

# Appelle CLAPI avec le compte défini en tête de script
appeler_clapi() {
    "$CLAPI" -u "$CLAPI_LOGIN" -p "$CLAPI_MOT_DE_PASSE" "$@" 2>&1
}

# Contrôle le compte et les pollers avant toute création : insister avec un
# mauvais mot de passe bloquerait le compte, et CLAPI rattache sans rien dire au
# poller par défaut un hôte dont le poller est inconnu
verifier_plateforme() {
    local connus poller
    connus=$(appeler_clapi -o INSTANCE -a show) \
        || echouer "CLAPI refuse le compte ${CLAPI_LOGIN} : ${connus}"
    connus=$(cut -d';' -f2 <<< "$connus")
    for poller in "${POLLERS[@]}"; do
        grep -qxF -- "$poller" <<< "$connus" || echouer "poller inconnu de Centreon : ${poller}"
    done
}

# Écarte une ligne du CSV ; $1 = numéro, $2 = raison
ignorer() {
    echo "[IGNORÉ] ligne $1 : $2"
    ignores=$(( ignores + 1 ))
}

# Crée un hôte et déploie les services de son modèle ; $1 = nom, $2 = ip, $3 = type
ajouter_hote() {
    local nom="$1" ip="$2" type="$3" sortie etat="CRÉÉ"
    local poller="${POLLERS[rang % ${#POLLERS[@]}]}"
    rang=$(( rang + 1 ))

    if (( simulation )); then
        echo "[SIMULÉ] ${nom} (${ip}) : ${MODELES[$type]}, ${poller}"
        return 0
    fi
    # CLAPI exige les six champs : le dernier « ; » reste, même sans groupe
    if ! sortie=$(appeler_clapi -o HOST -a ADD \
        -v "${nom};${nom};${ip};${MODELES[$type]};${poller};${GROUPES[$type]:-}"); then
        if ! grep -qi "already exist" <<< "$sortie"; then
            echo "[ÉCHEC] ${nom} : ${sortie}"
            echecs=$(( echecs + 1 ))
            return 1
        fi
        etat="EXISTANT"
    fi
    if ! sortie=$(appeler_clapi -o HOST -a APPLYTPL -v "$nom"); then
        echo "[ÉCHEC] ${nom} : modèle non appliqué : ${sortie}"
        echecs=$(( echecs + 1 ))
        return 1
    fi
    if [[ "$etat" == "CRÉÉ" ]]; then
        crees=$(( crees + 1 ))
        pollers_touches[$poller]=1
        echo "[CRÉÉ] ${nom} (${ip}) : ${MODELES[$type]}, ${poller}"
    else
        existants=$(( existants + 1 ))
        echo "[EXISTANT] ${nom} : modèle réappliqué, poller inchangé"
    fi
}

# ── Code principal ────────────────────────────────────────────────────────────

while getopts "f:nh" option; do
    case "$option" in
        f) fichier_csv="$OPTARG" ;;
        n) simulation=1 ;;
        h) afficher_aide ;;
        *) echo "Option invalide, voir -h" >&2; exit 1 ;;
    esac
done

[[ -r "$fichier_csv" ]] || echouer "fichier illisible : ${fichier_csv}"
if (( ! simulation )); then
    [[ -x "$CLAPI" ]] || echouer "CLAPI introuvable : ${CLAPI}"
    [[ -n "$CLAPI_LOGIN" && -n "$CLAPI_MOT_DE_PASSE" ]] \
        || echouer "CLAPI_LOGIN et CLAPI_MOT_DE_PASSE sont à remplir en tête de script"
    verifier_plateforme
fi

declare -A deja_lus=()
numero=0
# « || [[ -n … ]] » : une dernière ligne sans saut de ligne est lue aussi.
# Le CSV passe par le descripteur 3 pour que CLAPI ne puisse pas le consommer
while IFS=';' read -r -u 3 nom ip type _ || [[ -n "${nom:-}" ]]; do
    numero=$(( numero + 1 ))
    nom=$(nettoyer "${nom:-}")
    ip=$(nettoyer "${ip:-}")
    type=$(nettoyer "${type:-}")

    [[ -z "${nom}${ip}${type}" || "$nom" == \#* ]] && continue
    [[ "$numero" -eq 1 && "${ip,,}" == "ip" ]] && continue
    if [[ -z "$nom" || -z "$ip" || -z "$type" ]]; then
        ignorer "$numero" "champ manquant"
    elif ! ip_valide "$ip"; then
        ignorer "$numero" "adresse invalide « ${ip} » pour ${nom}"
    elif [[ -z "${MODELES[$type]:-}" ]]; then
        ignorer "$numero" "type inconnu « ${type} » pour ${nom}"
    elif [[ -n "${deja_lus[$nom]:-}" ]]; then
        ignorer "$numero" "${nom} déjà présent ligne ${deja_lus[$nom]}"
    else
        deja_lus[$nom]="$numero"
        ajouter_hote "$nom" "$ip" "$type" || true
    fi
done 3< "$fichier_csv"

echo "────────────────────────────────────────"
if (( simulation )); then
    echo "Simulation : ${rang} hôtes à importer, ${ignores} lignes ignorées. Rien n'a été créé."
else
    echo "Créés : ${crees} · Déjà présents : ${existants} · Échecs : ${echecs} · Lignes ignorées : ${ignores}"
    if (( ${#pollers_touches[@]} )); then
        echo "Configuration à exporter :"
        for poller in "${POLLERS[@]}"; do
            [[ -n "${pollers_touches[$poller]:-}" ]] && echo "  centreon -a APPLYCFG -v '${poller}'"
        done
    fi
    (( existants )) && echo "Exporter aussi les pollers des hôtes déjà présents."
fi
(( echecs == 0 && ignores == 0 ))
