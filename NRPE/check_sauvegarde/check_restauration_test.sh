#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_restauration_test.sh
# Description : Restaure réellement un fichier témoin depuis une sauvegarde et
#               vérifie son intégrité : répond à « la sauvegarde est-elle
#               restaurable ? » et non « existe-t-elle ? ». Espacé par un cache,
#               car l'opération est coûteuse
# Version     : 1.2
# Modif       : 1.2 : déclaration et affectation séparées
# Usage       : ./check_restauration_test.sh -m <tar|restic|borg|commande>
#               -a <archive_ou_depot> -f <fichier_temoin> [-S <somme_sha256>]
#               [-C <commande>] [-P <fichier_motdepasse>] [-A <archive_borg>]
#               [-I <intervalle_heures>] [-w <warn_s>] [-c <crit_s>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly REPERTOIRE_CACHE="/var/cache/centreon"

mode=""
archive=""
fichier_temoin=""
somme_attendue=""
commande_restauration=""
fichier_motdepasse=""
archive_borg=""
intervalle_heures=24
seuil_warning=""
seuil_critical=""
libelle=""
delai=600

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> -a <archive_ou_depot> -f <fichier_temoin> [options]

  -m  Mode (obligatoire) : tar, restic, borg, commande
  -a  Archive tar, dépôt Restic/Borg (obligatoire sauf en mode commande)
  -f  Chemin du fichier témoin à restaurer, tel qu'il figure dans la sauvegarde
  -S  Somme SHA-256 attendue du fichier restauré
  -C  Commande de restauration en mode commande (%DEST% est remplacé par la cible)
  -P  Fichier de mot de passe / phrase de passe du dépôt
  -A  Nom de l'archive Borg (défaut : la plus récente)
  -I  Intervalle minimal en heures entre deux restaurations (défaut 24)
  -w  Seuil warning sur la durée de restauration, en secondes
  -c  Seuil critical sur la durée de restauration, en secondes
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 600)

La restauration se fait dans un répertoire temporaire, supprimé à la fin.
AIDE
}

while getopts "m:a:f:S:C:P:A:I:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        a) archive="$OPTARG" ;;
        f) fichier_temoin="$OPTARG" ;;
        S) somme_attendue="$OPTARG" ;;
        C) commande_restauration="$OPTARG" ;;
        P) fichier_motdepasse="$OPTARG" ;;
        A) archive_borg="$OPTARG" ;;
        I) intervalle_heures="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$mode" ]] && { echo "UNKNOWN - Mode manquant (-m)"; exit $UNKNOWN; }
[[ "$mode" != "commande" && -z "$archive" ]] && { echo "UNKNOWN - Archive ou dépôt manquant (-a)"; exit $UNKNOWN; }
[[ "$mode" == "commande" && -z "$commande_restauration" ]] && { echo "UNKNOWN - Commande manquante (-C)"; exit $UNKNOWN; }
[[ "$mode" != "commande" && -z "$fichier_temoin" ]] && { echo "UNKNOWN - Fichier témoin manquant (-f)"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Test de restauration"

mkdir -p "$REPERTOIRE_CACHE" 2>/dev/null
# Tous les paramètres discriminants entrent dans l'empreinte : deux services qui testent
# la même archive avec des attentes différentes ne doivent pas partager de cache
empreinte=$(echo "${mode}_${archive}_${fichier_temoin}_${somme_attendue}_${archive_borg}_${commande_restauration}" | md5sum | cut -c1-16)
fichier_cache="${REPERTOIRE_CACHE}/restauration_test_${empreinte}.dat"
maintenant=$(date +%s)

# Une restauration coûte cher : on rejoue le dernier verdict tant que l'intervalle n'est pas écoulé
if [[ -r "$fichier_cache" ]]; then
    IFS='|' read -r date_test code_test duree_test message_test < "$fichier_cache"
    if [[ -n "$date_test" ]] && [[ $(( (maintenant - date_test) / 3600 )) -lt $intervalle_heures ]]; then
        age_resultat=$(( (maintenant - date_test) / 3600 ))
        perfdata="'duree_restauration'=${duree_test}s;${seuil_warning};${seuil_critical};0 'restaurable'=$([[ $code_test -eq 0 ]] && echo 1 || echo 0);;;0;1"
        if [[ "$code_test" -eq 0 ]]; then
            if [[ -n "$seuil_critical" && "$duree_test" -ge "$seuil_critical" ]]; then
                echo "CRITICAL - ${libelle} : ${message_test} (test d'il y a ${age_resultat}h) | ${perfdata}"
                exit $CRITICAL
            elif [[ -n "$seuil_warning" && "$duree_test" -ge "$seuil_warning" ]]; then
                echo "WARNING - ${libelle} : ${message_test} (test d'il y a ${age_resultat}h) | ${perfdata}"
                exit $WARNING
            fi
            echo "OK - ${libelle} : ${message_test} (test d'il y a ${age_resultat}h) | ${perfdata}"
            exit $OK
        fi
        echo "CRITICAL - ${libelle} : ${message_test} (test d'il y a ${age_resultat}h) | ${perfdata}"
        exit $CRITICAL
    fi
fi

repertoire_temporaire=$(mktemp -d) || { echo "UNKNOWN - Répertoire temporaire impossible"; exit $UNKNOWN; }
trap 'rm -rf "$repertoire_temporaire"' EXIT

# Enregistre le verdict pour les prochains passages puis sort
conclure() {
    local code="$1" duree="$2" message="$3"
    # Seuls les succès sont mis en cache : après un échec, on retente au prochain passage
    # plutôt que de figer l'alerte pendant tout l'intervalle
    if [[ "$code" -eq 0 ]]; then
        echo "${maintenant}|${code}|${duree}|${message}" > "$fichier_cache" 2>/dev/null
    else
        rm -f "$fichier_cache" 2>/dev/null
    fi
    local perfdata
    perfdata="'duree_restauration'=${duree}s;${seuil_warning};${seuil_critical};0 'restaurable'=$([[ $code -eq 0 ]] && echo 1 || echo 0);;;0;1"
    if [[ "$code" -ne 0 ]]; then
        echo "CRITICAL - ${libelle} : ${message} | ${perfdata}"
        exit $CRITICAL
    fi
    if [[ -n "$seuil_critical" ]] && [[ "$duree" -ge "$seuil_critical" ]]; then
        echo "CRITICAL - ${libelle} : ${message} | ${perfdata}"
        exit $CRITICAL
    elif [[ -n "$seuil_warning" ]] && [[ "$duree" -ge "$seuil_warning" ]]; then
        echo "WARNING - ${libelle} : ${message} | ${perfdata}"
        exit $WARNING
    fi
    echo "OK - ${libelle} : ${message} | ${perfdata}"
    exit $OK
}

debut=$(date +%s)

case "$mode" in
    tar)
        [[ ! -r "$archive" ]] && conclure 1 0 "archive illisible : ${archive}"
        sortie=$(timeout "$delai" tar -xf "$archive" -C "$repertoire_temporaire" "$fichier_temoin" 2>&1)
        [[ $? -ne 0 ]] && conclure 1 $(( $(date +%s) - debut )) "extraction impossible ($(echo "$sortie" | head -1 | cut -c1-100))"
        chemin_restaure="${repertoire_temporaire}/${fichier_temoin}"
        ;;

    restic)
        command -v restic >/dev/null 2>&1 || { echo "UNKNOWN - restic introuvable"; exit $UNKNOWN; }
        [[ -n "$fichier_motdepasse" ]] && export RESTIC_PASSWORD_FILE="$fichier_motdepasse"
        sortie=$(timeout "$delai" restic -r "$archive" --no-lock restore latest \
                 --target "$repertoire_temporaire" --include "$fichier_temoin" 2>&1)
        [[ $? -ne 0 ]] && conclure 1 $(( $(date +%s) - debut )) "restauration impossible ($(echo "$sortie" | grep -iE 'error|fatal' | head -1 | cut -c1-100))"
        chemin_restaure="${repertoire_temporaire}/${fichier_temoin#/}"
        ;;

    borg)
        command -v borg >/dev/null 2>&1 || { echo "UNKNOWN - borg introuvable"; exit $UNKNOWN; }
        if [[ -n "$fichier_motdepasse" ]]; then
            BORG_PASSPHRASE=$(head -1 "$fichier_motdepasse"); export BORG_PASSPHRASE
        fi
        if [[ -z "$archive_borg" ]]; then
            archive_borg=$(timeout "$delai" borg list --short "$archive" 2>/dev/null | tail -1)
            [[ -z "$archive_borg" ]] && conclure 1 $(( $(date +%s) - debut )) "aucune archive dans le dépôt"
        fi
        sortie=$(cd "$repertoire_temporaire" && timeout "$delai" borg extract "${archive}::${archive_borg}" "$fichier_temoin" 2>&1)
        [[ $? -ne 0 ]] && conclure 1 $(( $(date +%s) - debut )) "extraction impossible ($(echo "$sortie" | head -1 | cut -c1-100))"
        chemin_restaure="${repertoire_temporaire}/${fichier_temoin#/}"
        ;;

    commande)
        commande_finale=${commande_restauration//%DEST%/$repertoire_temporaire}
        sortie=$(timeout "$delai" bash -c "$commande_finale" 2>&1)
        [[ $? -ne 0 ]] && conclure 1 $(( $(date +%s) - debut )) "commande de restauration en échec ($(echo "$sortie" | head -1 | cut -c1-100))"
        chemin_restaure="${repertoire_temporaire}/${fichier_temoin#/}"
        [[ -z "$fichier_temoin" ]] && chemin_restaure="$repertoire_temporaire"
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (tar, restic, borg, commande)"
        exit $UNKNOWN
        ;;
esac

duree=$(( $(date +%s) - debut ))

if [[ -d "$chemin_restaure" ]]; then
    nombre=$(find "$chemin_restaure" -type f 2>/dev/null | wc -l)
    [[ "$nombre" -eq 0 ]] && conclure 1 "$duree" "restauration vide"
    conclure 0 "$duree" "${nombre} fichier(s) restauré(s) en ${duree}s"
fi

[[ ! -f "$chemin_restaure" ]] && conclure 1 "$duree" "fichier témoin absent après restauration"

taille=$(stat -c %s "$chemin_restaure" 2>/dev/null)
[[ "${taille:-0}" -eq 0 ]] && conclure 1 "$duree" "fichier témoin restauré vide"

if [[ -n "$somme_attendue" ]]; then
    somme_obtenue=$(sha256sum "$chemin_restaure" 2>/dev/null | cut -d' ' -f1)
    if [[ "$somme_obtenue" != "$somme_attendue" ]]; then
        conclure 1 "$duree" "empreinte différente de l'attendue (fichier restauré corrompu)"
    fi
    conclure 0 "$duree" "fichier restauré et empreinte conforme (${taille} octets, ${duree}s)"
fi

conclure 0 "$duree" "fichier restauré (${taille} octets, ${duree}s)"
