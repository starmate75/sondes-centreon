#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sauvegarde_postgres.sh
# Description : Juge les sauvegardes PostgreSQL de backup_postgres.sh : dernier
#               passage, âge, archives présentes et entières, base disparue,
#               taille en chute et dernier test de restauration
# Version     : 3.0
# Usage       : ./check_sauvegarde_postgres.sh [-d <dossier>] [-w <heures>]
#               [-c <heures>] [-b <pourcent>] [-r <jours>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un « Sauvegarde OK » dans un journal dit que le script s'est terminé, pas que
# les fichiers sont encore là ni qu'ils se restaurent. La sonde lit l'état écrit
# par le script, puis contrôle les archives elles-mêmes.
#
# Droits : compte postgres, donc « sudo -u postgres » dans la commande NRPE
#
# Contrôles :
#   - dernier passage en échec → CRITICAL, avec l'erreur de PostgreSQL
#   - dernière réussite plus vieille que -w / -c heures (défaut 26 / 50)
#   - archive du dernier jeu absente ou de taille différente du manifeste →
#     CRITICAL
#   - base présente dans le jeu précédent et absente du dernier → WARNING
#   - taille en baisse d'au moins -b % sur le jeu précédent (défaut 50) → WARNING
#   - test de restauration en échec → CRITICAL ; jamais fait ou plus vieux que
#     -r jours (défaut 15, 0 = ne pas contrôler) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Dossier par défaut (/var/backups/postgres) :
#   ./check_sauvegarde_postgres.sh
#
#   Sauvegarde toutes les six heures, sans test de restauration :
#   ./check_sauvegarde_postgres.sh -d /srv/sauvegardes/postgres -w 8 -c 14 -r 0
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_sauvegarde_postgres]=/usr/bin/sudo -u postgres /usr/lib/nagios/plugins/check_sauvegarde_postgres.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

dossier="/var/backups/postgres"
seuil_warning=26
seuil_critical=50
baisse=50
jours_restauration=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Dossier des sauvegardes (défaut /var/backups/postgres)
  -w  Âge de la dernière réussite avant WARNING, en heures (défaut 26)
  -c  Âge de la dernière réussite avant CRITICAL, en heures (défaut 50)
  -b  Baisse de taille sur le jeu précédent avant WARNING, en % (défaut 50)
  -r  Âge du test de restauration avant WARNING, en jours (défaut 15, 0 = ignoré)
AIDE
}

while getopts "d:w:c:b:r:h" opt; do
    case $opt in
        d) dossier="${OPTARG%/}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        b) baisse="$OPTARG" ;;
        r) jours_restauration="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical baisse jours_restauration; do
    [[ "${!nombre}" =~ ^(0|[1-9][0-9]*)$ ]] || { echo "UNKNOWN - Nombre entier attendu pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Sauvegarde PostgreSQL"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Mémorise un problème et élève l'état ; les CRITICAL passent en tête de la sortie
signaler() {
    (( $1 > etat )) && etat=$1
    if (( $1 == CRITICAL )); then
        problemes=("${problemes[@]:0:critiques_vus}" "$2" "${problemes[@]:critiques_vus}")
        critiques_vus=$((critiques_vus + 1))
    else
        problemes+=("$2")
    fi
}

# Sort en UNKNOWN : la sonde ne peut pas juger
abandonner() {
    echo "UNKNOWN - ${prefixe} : $1"
    exit $UNKNOWN
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
}

# Lit une clé d'un fichier d'état : fichier, clé
lire() {
    sed -n "s/^$2=//p" "$1" | head -n 1
}

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets sont retirés : la base Centreon en
# utf8mb3 refuserait la sortie entière
conclure() {
    local -a noms=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

[[ -d "$dossier" ]] || abandonner "dossier ${dossier} absent ou inaccessible à $(id -un)"
[[ -r "$dossier" && -x "$dossier" ]] || abandonner "${dossier} illisible par $(id -un), exécuter par sudo -u postgres"

fichier_etat="${dossier}/etat"
[[ -e "$fichier_etat" ]] || { signaler $CRITICAL "aucun passage de backup_postgres.sh dans ${dossier}"; conclure ""; }
[[ -r "$fichier_etat" ]] || abandonner "${fichier_etat} illisible par $(id -un)"

maintenant=$(date +%s)
resultat=$(lire "$fichier_etat" resultat)
reussite=$(lire "$fichier_etat" derniere_reussite)
jeu=$(lire "$fichier_etat" jeu)
duree=$(lire "$fichier_etat" duree)
[[ "$resultat" == "OK" || "$resultat" == "ECHEC" ]] || abandonner "${fichier_etat} invalide"

[[ "$resultat" == "ECHEC" ]] && signaler $CRITICAL "dernier passage en échec ($(lire "$fichier_etat" message))"
[[ "$reussite" =~ ^[0-9]+$ && -n "$jeu" ]] || { signaler $CRITICAL "aucune sauvegarde réussie"; conclure ""; }

age=$(( (maintenant - reussite) / 3600 ))
if (( age >= seuil_critical )); then signaler $CRITICAL "dernière réussite il y a ${age} h (seuil ${seuil_critical} h)"
elif (( age >= seuil_warning )); then signaler $WARNING "dernière réussite il y a ${age} h (seuil ${seuil_warning} h)"; fi

# Archives du dernier jeu, confrontées à son manifeste
manifeste="${dossier}/${jeu}/MANIFESTE"
bases=0; tables=0; total=0
if [[ ! -e "$manifeste" ]]; then
    signaler $CRITICAL "jeu ${jeu} absent du disque"
else
    [[ -r "$manifeste" ]] || abandonner "${manifeste} illisible par $(id -un)"
    [[ -s "${dossier}/${jeu}/globales.sql" ]] || signaler $CRITICAL "globales.sql (rôles) absent ou vide"
    while IFS=$'\t' read -r fichier base nb_tables taille; do
        bases=$((bases + 1)); tables=$((tables + nb_tables)); total=$((total + taille))
        reelle=$(stat -c %s "${dossier}/${jeu}/${fichier}" 2>/dev/null)
        if [[ -z "$reelle" ]]; then signaler $CRITICAL "${base} : archive absente"
        elif (( reelle != taille )); then signaler $CRITICAL "${base} : archive de $(octets "$reelle") au lieu de $(octets "$taille")"; fi
    done < "$manifeste"
    (( bases == 0 )) && signaler $CRITICAL "jeu ${jeu} sans aucune base"
fi

# Comparaison au jeu précédent
mapfile -t jeux < <(find "$dossier" -mindepth 1 -maxdepth 1 -type d -name '20??-??-??_??????' -printf '%f\n' | sort)
precedent=""
for candidat in "${jeux[@]}"; do [[ "$candidat" < "$jeu" ]] && precedent="$candidat"; done
if (( bases > 0 )) && [[ -n "$precedent" && -r "${dossier}/${precedent}/MANIFESTE" ]]; then
    while IFS= read -r base; do
        [[ -n "$base" ]] && signaler $WARNING "base ${base} absente du dernier jeu, présente dans le précédent"
    done < <(LC_ALL=C comm -13 <(cut -f 2 "$manifeste" | LC_ALL=C sort) <(cut -f 2 "${dossier}/${precedent}/MANIFESTE" | LC_ALL=C sort))
    total_precedent=$(awk -F '\t' '{ t += $4 } END { printf "%d", t }' "${dossier}/${precedent}/MANIFESTE")
    if (( total_precedent > 0 )); then
        ecart=$(( (total_precedent - total) * 100 / total_precedent ))
        (( ecart >= baisse )) && signaler $WARNING "taille en baisse de ${ecart} % ($(octets "$total_precedent") puis $(octets "$total"))"
    fi
fi

mesure age "$age" "h" "$seuil_warning" "$seuil_critical"
mesure taille "$total" "B"
mesure duree "${duree:-0}" "s"
mesure bases "$bases"
mesure tables "$tables"
mesure jeux "${#jeux[@]}"

texte_restauration=""
if (( jours_restauration > 0 )); then
    fichier_test="${dossier}/etat_restauration"
    if [[ ! -e "$fichier_test" ]]; then
        signaler $WARNING "restauration jamais testée"
    else
        fin_test=$(lire "$fichier_test" fin)
        [[ "$fin_test" =~ ^[0-9]+$ ]] || abandonner "${fichier_test} invalide ou illisible"
        age_test=$(( (maintenant - fin_test) / 86400 ))
        if [[ "$(lire "$fichier_test" resultat)" != "OK" ]]; then
            signaler $CRITICAL "test de restauration en échec ($(lire "$fichier_test" message))"
        elif (( age_test >= jours_restauration )); then
            signaler $WARNING "dernier test de restauration il y a ${age_test} j (seuil ${jours_restauration} j)"
        fi
        mesure age_restauration "$age_test" "d" "$jours_restauration"
        texte_restauration=", restauration testée il y a ${age_test} j"
    fi
fi

conclure "${bases} base(s), ${tables} table(s), $(octets "$total"), il y a ${age} h${texte_restauration}"
