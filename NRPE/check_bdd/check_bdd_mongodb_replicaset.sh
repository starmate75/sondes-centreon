#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mongodb_replicaset.sh
# Description : Supervise un jeu de réplicas MongoDB : présence d'un primaire,
#               membres injoignables, retard de réplication des secondaires et
#               fenêtre de l'oplog
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_mongodb_replicaset.sh -m <primaire|membres|retard|oplog>
#               [-H <uri>] [-u <utilisateur>] [-p <motdepasse>] [-n <nb_membres>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode=""
uri="mongodb://localhost:27017"
utilisateur=""
motdepasse=""
nb_membres=""
seuil_warning=""
seuil_critical=""
libelle=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode (obligatoire) :
        primaire présence d'un primaire élu dans le jeu de réplicas
        membres  membres injoignables ou en état anormal
        retard   retard de réplication du secondaire le plus en retard, en secondes
        oplog    fenêtre de rétention de l'oplog, en heures (alerte si trop COURTE)
  -H  URI de connexion (défaut mongodb://localhost:27017)
  -u  Utilisateur
  -p  Mot de passe
  -n  Nombre de membres attendus
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 20)

Prérequis : mongosh dans le PATH.
AIDE
}

while getopts "m:H:u:p:n:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        H) uri="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        p) motdepasse="$OPTARG" ;;
        n) nb_membres="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$mode" ]] && { echo "UNKNOWN - Mode manquant (-m)"; exit $UNKNOWN; }
command -v mongosh >/dev/null 2>&1 || { echo "UNKNOWN - mongosh introuvable"; exit $UNKNOWN; }
command -v jq >/dev/null 2>&1      || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Jeu de réplicas MongoDB"

arguments=("$uri" --quiet --norc)
[[ -n "$utilisateur" ]] && arguments+=(-u "$utilisateur")
[[ -n "$motdepasse"  ]] && arguments+=(-p "$motdepasse")

# Exécute du JavaScript côté serveur et retourne du JSON
interroger() {
    timeout "$delai" mongosh "${arguments[@]}" --eval "$1" 2>&1
}

# Compare une valeur à un seuil, seuil vide = jamais atteint
depasse() {
    local v="$1" s="$2"
    [[ -z "$s" ]] && return 1
    awk -v v="$v" -v s="$s" 'BEGIN { exit !(v >= s) }'
}

if [[ "$mode" == "oplog" ]]; then
    [[ -z "$seuil_warning"  ]] && seuil_warning=24
    [[ -z "$seuil_critical" ]] && seuil_critical=6
    # La fenêtre se déduit des bornes de l'oplog : premier et dernier enregistrement
    sortie=$(interroger 'var o = db.getSiblingDB("local").oplog.rs;
        var premier = o.find().sort({$natural:1}).limit(1).next().ts.t;
        var dernier = o.find().sort({$natural:-1}).limit(1).next().ts.t;
        JSON.stringify({heures: (dernier - premier) / 3600})')
    code=$?
    [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
    heures=$(echo "$sortie" | grep -o '{.*}' | jq -r '.heures // empty' 2>/dev/null)
    [[ -z "$heures" ]] && { echo "CRITICAL - ${libelle} : oplog illisible ($(echo "$sortie" | head -1 | cut -c1-120))"; exit $CRITICAL; }
    heures=$(awk -v v="$heures" 'BEGIN{ printf "%.1f", v }')

    perfdata="'fenetre_oplog'=${heures}h;${seuil_warning};${seuil_critical};0"
    # Une fenêtre trop COURTE empêche un secondaire en retard de rattraper sans resynchronisation
    if awk -v v="$heures" -v s="$seuil_critical" 'BEGIN{ exit !(v <= s) }'; then
        echo "CRITICAL - ${libelle} : fenêtre d'oplog de ${heures}h seulement | ${perfdata}"; exit $CRITICAL
    elif awk -v v="$heures" -v s="$seuil_warning" 'BEGIN{ exit !(v <= s) }'; then
        echo "WARNING - ${libelle} : fenêtre d'oplog de ${heures}h | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : fenêtre d'oplog de ${heures}h | ${perfdata}"
    exit $OK
fi

sortie=$(interroger 'JSON.stringify(rs.status())')
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }

json=$(echo "$sortie" | grep -o '{.*}' | head -1)
if [[ -z "$json" ]] || ! echo "$json" | jq -e . >/dev/null 2>&1; then
    echo "CRITICAL - ${libelle} : connexion impossible ou jeu de réplicas absent ($(echo "$sortie" | grep -v '^$' | head -1 | cut -c1-120))"
    exit $CRITICAL
fi
if [[ "$(echo "$json" | jq -r '.ok // 0')" != "1" ]]; then
    echo "UNKNOWN - ${libelle} : $(echo "$json" | jq -r '.errmsg // "jeu de réplicas non configuré"' | cut -c1-120)"
    exit $UNKNOWN
fi

nom_jeu=$(echo "$json" | jq -r '.set // "?"')
total=$(echo "$json" | jq -r '.members | length')

case "$mode" in
    primaire)
        primaires=$(echo "$json" | jq -r '[.members[] | select(.stateStr == "PRIMARY")] | length')
        nom_primaire=$(echo "$json" | jq -r '[.members[] | select(.stateStr == "PRIMARY")][0].name // "aucun"')
        perfdata="'primaires'=${primaires};;;0;1 'membres'=${total};;;0"

        if [[ "$primaires" -eq 0 ]]; then
            echo "CRITICAL - ${libelle} ${nom_jeu} : aucun primaire élu, le jeu n'accepte plus d'écriture | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ "$primaires" -gt 1 ]]; then
            echo "CRITICAL - ${libelle} ${nom_jeu} : ${primaires} primaires simultanés | ${perfdata}"
            exit $CRITICAL
        fi
        echo "OK - ${libelle} ${nom_jeu} : primaire ${nom_primaire}, ${total} membre(s) | ${perfdata}"
        exit $OK
        ;;

    membres)
        sains=$(echo "$json" | jq -r '[.members[] | select(.health == 1 and (.stateStr == "PRIMARY" or .stateStr == "SECONDARY" or .stateStr == "ARBITER"))] | length')
        anormaux=$(echo "$json" | jq -r '[.members[] | select(.health != 1 or (.stateStr != "PRIMARY" and .stateStr != "SECONDARY" and .stateStr != "ARBITER")) | .name + "(" + .stateStr + ")"] | join(" ")')
        perfdata="'membres_sains'=${sains};;;0;${total} 'membres'=${total};;;0"

        if [[ -n "$anormaux" ]]; then
            echo "CRITICAL - ${libelle} ${nom_jeu} : ${sains}/${total} membre(s) sain(s), anomalies : ${anormaux} | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ -n "$nb_membres" ]] && [[ "$total" -ne "$nb_membres" ]]; then
            echo "CRITICAL - ${libelle} ${nom_jeu} : ${total} membre(s) au lieu de ${nb_membres} attendus | ${perfdata}"
            exit $CRITICAL
        fi
        echo "OK - ${libelle} ${nom_jeu} : ${total} membre(s), tous sains | ${perfdata}"
        exit $OK
        ;;

    retard)
        [[ -z "$seuil_warning"  ]] && seuil_warning=30
        [[ -z "$seuil_critical" ]] && seuil_critical=300
        horodatage_primaire=$(echo "$json" | jq -r '[.members[] | select(.stateStr == "PRIMARY")][0].optimeDate // empty')
        if [[ -z "$horodatage_primaire" ]]; then
            echo "CRITICAL - ${libelle} ${nom_jeu} : aucun primaire, retard incalculable"
            exit $CRITICAL
        fi
        date_primaire=$(date -d "$horodatage_primaire" +%s 2>/dev/null)
        pire=0; nom_pire=""; mesures=0
        while IFS=$'\t' read -r nom horodatage; do
            [[ -z "$horodatage" ]] && continue
            date_membre=$(date -d "$horodatage" +%s 2>/dev/null)
            [[ -z "$date_membre" ]] && continue
            mesures=$((mesures + 1))
            ecart=$((date_primaire - date_membre))
            [[ $ecart -lt 0 ]] && ecart=0
            if [[ $ecart -gt $pire ]]; then pire=$ecart; nom_pire="$nom"; fi
        done <<< "$(echo "$json" | jq -r '.members[] | select(.stateStr == "SECONDARY") | .name + "\t" + (.optimeDate // "")')"

        [[ "$mesures" -eq 0 ]] && { echo "CRITICAL - ${libelle} ${nom_jeu} : aucun secondaire en état SECONDARY sur ${total} membre(s), plus de réplication"; exit $CRITICAL; }
        perfdata="'retard'=${pire}s;${seuil_warning};${seuil_critical};0 'membres'=${total};;;0"
        if depasse "$pire" "$seuil_critical"; then
            echo "CRITICAL - ${libelle} ${nom_jeu} : ${pire}s de retard sur ${nom_pire} | ${perfdata}"; exit $CRITICAL
        elif depasse "$pire" "$seuil_warning"; then
            echo "WARNING - ${libelle} ${nom_jeu} : ${pire}s de retard sur ${nom_pire} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} ${nom_jeu} : retard maximal de ${pire}s | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (primaire, membres, retard, oplog)"
        exit $UNKNOWN
        ;;
esac
