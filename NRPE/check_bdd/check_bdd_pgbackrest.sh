#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_pgbackrest.sh
# Description : Vérifie les sauvegardes pgBackRest de chaque stanza : état
#               du dépôt, âge de la dernière sauvegarde complète et de la
#               dernière sauvegarde de tout type, sauvegardes en erreur et
#               continuité de l'archive WAL
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_pgbackrest.sh [-s <stanza>] [-f <config>]
#               [-w <heures>] [-c <heures>] [-W <jours>] [-X <jours>]
#               [-a] [-u <utilisateur>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Lit « pgbackrest info --output=json », qui interroge le dépôt (local, SSH,
# S3, Azure, GCS) tel que la configuration le décrit. Chaque stanza est
# jugée :
#   - statut du dépôt différent de « ok »                     → CRITICAL
#     (stanza absente, aucune sauvegarde valide, version de
#     PostgreSQL différente de celle de la stanza, dépôt injoignable)
#   - dernière sauvegarde (full, diff ou incr) ≥ -w / -c heures → WARNING / CRITICAL
#     (défaut 26 / 50 : une sauvegarde quotidienne manquée, puis deux)
#   - dernière sauvegarde complète ≥ -W / -X jours            → WARNING / CRITICAL
#     (défaut 8 / 15 : plan hebdomadaire)
#   - dernière sauvegarde marquée en erreur (pages corrompues
#     détectées par la vérification des sommes de contrôle)   → WARNING
# Une sauvegarde en cours (verrou tenu) est signalée sans changer l'état.
# Avec -a, la sonde lance en plus « pgbackrest check », qui force un
# changement de segment WAL et vérifie qu'il arrive au dépôt : contrôle
# complet de l'archivage, mais il écrit dans le dépôt et prend quelques
# secondes ; à réserver à un contrôle espacé.
#
# Exécution locale (NRPE) sur le serveur PostgreSQL ou le serveur de
# sauvegarde : pgbackrest doit lire sa configuration et joindre le dépôt.
# -u lance pgbackrest sous un autre compte (sudo -n -u postgres), le dépôt
# et la configuration n'étant en général lisibles que par postgres :
#   nagios ALL=(postgres) NOPASSWD: /usr/bin/pgbackrest
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Toutes les stanzas, en tant que postgres :
#   ./check_bdd_pgbackrest.sh -u postgres
#
#   Une stanza, sauvegardes complètes quotidiennes :
#   ./check_bdd_pgbackrest.sh -u postgres -s main -W 2 -X 3
#
#   --- Intégration NRPE ---
#   command[check_pgbackrest]=/usr/lib/nagios/plugins/check_bdd_pgbackrest.sh -u postgres
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_pgbackrest
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

stanza=""
fichier_config=""
age_warning=26
age_critical=50
complete_warning=8
complete_critical=15
verifier_archive=0
utilisateur=""
delai=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -s  Stanza à contrôler (défaut : toutes)
  -f  Fichier de configuration pgBackRest (défaut : celui de pgbackrest)
  -w  Âge de la dernière sauvegarde avant WARNING, en heures (défaut 26)
  -c  Âge de la dernière sauvegarde avant CRITICAL, en heures (défaut 50)
  -W  Âge de la dernière sauvegarde complète avant WARNING, en jours (défaut 8)
  -X  Âge de la dernière sauvegarde complète avant CRITICAL, en jours (défaut 15)
  -a  Lancer aussi « pgbackrest check » (vérification de l'archivage WAL)
  -u  Exécuter pgbackrest sous ce compte, par sudo -n (ex. postgres)
  -t  Délai maximum en secondes (défaut 50)
AIDE
}

while getopts "s:f:w:c:W:X:au:t:h" opt; do
    case $opt in
        s) stanza="$OPTARG" ;;
        f) fichier_config="$OPTARG" ;;
        w) age_warning="$OPTARG" ;;
        c) age_critical="$OPTARG" ;;
        W) complete_warning="$OPTARG" ;;
        X) complete_critical="$OPTARG" ;;
        a) verifier_archive=1 ;;
        u) utilisateur="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v pgbackrest >/dev/null 2>&1 || { echo "UNKNOWN - pgbackrest introuvable"; exit $UNKNOWN; }
command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq introuvable"; exit $UNKNOWN; }

commande=()
[[ -n "$utilisateur" && "$utilisateur" != "$(id -un)" ]] && commande=(sudo -n -u "$utilisateur")
commande+=(pgbackrest)
[[ -n "$fichier_config" ]] && commande+=("--config=${fichier_config}")
[[ -n "$stanza" ]] && commande+=("--stanza=${stanza}")

json=$(timeout -k 5 "$delai" "${commande[@]}" info --output=json 2>&1)
code=$?
if (( code != 0 )) && grep -q '^sudo:' <<< "$json"; then
    echo "UNKNOWN - pgBackRest : sudo refusé vers ${utilisateur} ($(grep -m1 '^sudo:' <<< "$json" | cut -c1-120))"; exit $UNKNOWN
fi
(( code == 124 )) && { echo "UNKNOWN - pgBackRest : délai de ${delai} s dépassé"; exit $UNKNOWN; }
if (( code != 0 )) || ! jq -e 'type == "array"' >/dev/null 2>&1 <<< "$json"; then
    echo "CRITICAL - pgBackRest : info en échec ($(grep -m1 -E 'ERROR|sudo' <<< "$json" | sed -E 's/.*ERROR: (\[[0-9]+\]: )?//' | cut -c1-150))"
    exit $CRITICAL
fi
(( $(jq 'length' <<< "$json") == 0 )) && { echo "UNKNOWN - pgBackRest : aucune stanza configurée"; exit $UNKNOWN; }

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

maintenant=$(date +%s)
pire_age=0
pire_complete=0
nb_stanzas=0
resume=()
# Une ligne par stanza : nom, code et message d'état, verrou, dernière
# sauvegarde (fin, type, erreur), dernière complète, plage d'archive WAL
while IFS=$'\x1f' read -r nom code_etat message verrou fin type erreur fin_complete archive; do
    [[ -z "$nom" ]] && continue
    nb_stanzas=$((nb_stanzas + 1))
    if [[ "$code_etat" != "0" ]]; then
        if [[ "$nom" == "[invalid]" ]]; then
            signaler $CRITICAL "dépôt illisible : ${message}"
        else
            signaler $CRITICAL "stanza ${nom} : ${message} (code ${code_etat})"
        fi
        continue
    fi
    age=$(( (maintenant - fin) / 3600 ))
    age_complete=-1
    [[ -n "$fin_complete" ]] && age_complete=$(( (maintenant - fin_complete) / 86400 ))
    (( age > pire_age )) && pire_age=$age
    (( age_complete > pire_complete )) && pire_complete=$age_complete

    if (( age >= age_critical )); then
        signaler $CRITICAL "stanza ${nom} : dernière sauvegarde (${type}) il y a ${age} h"
    elif (( age >= age_warning )); then
        signaler $WARNING "stanza ${nom} : dernière sauvegarde (${type}) il y a ${age} h"
    fi
    if (( age_complete < 0 )); then
        signaler $CRITICAL "stanza ${nom} : aucune sauvegarde complète"
    elif (( age_complete >= complete_critical )); then
        signaler $CRITICAL "stanza ${nom} : dernière sauvegarde complète il y a ${age_complete} j"
    elif (( age_complete >= complete_warning )); then
        signaler $WARNING "stanza ${nom} : dernière sauvegarde complète il y a ${age_complete} j"
    fi
    [[ "$erreur" == "true" ]] && signaler $WARNING "stanza ${nom} : la dernière sauvegarde a relevé des pages corrompues"
    texte="${nom} ${type} il y a ${age} h, complète il y a ${age_complete} j"
    [[ "$verrou" == "true" ]] && texte+=" (sauvegarde en cours)"
    [[ -n "$archive" ]] && texte+=", WAL ${archive}"
    resume+=("$texte")
done < <(jq -r '.[] | [
        .name, (.status.code | tostring),
        ([(.repo // [])[] | select(.status.code != 0) | "dépôt \(.key) : \(.status.message)"] | if length > 0 then join(", ") else null end) // .status.message,
        ((.status.lock.backup.held // false) | tostring),
        ((.backup // []) | last | .timestamp.stop // 0 | tostring),
        ((.backup // []) | last | .type // ""),
        ((.backup // []) | last | .error // false | tostring),
        ([(.backup // [])[] | select(.type == "full")] | last | .timestamp.stop // "" | tostring),
        ((.archive // []) | map(select(.min != null)) | last | if . then "\(.min)…\(.max)" else "" end)
    ] | join("\u001f")' <<< "$json")

if (( verifier_archive == 1 && etat < CRITICAL )); then
    verif=$(timeout -k 5 $(( delai > SECONDS ? delai - SECONDS : 1 )) "${commande[@]}" check 2>&1)
    (( $? != 0 )) && signaler $CRITICAL "pgbackrest check en échec : $(grep -m1 'ERROR' <<< "$verif" | sed -E 's/.*ERROR: (\[[0-9]+\]: )?//' | cut -c1-150)"
fi

perfdata="'age_derniere'=${pire_age}h;${age_warning};${age_critical};0 'age_complete'=${pire_complete}d;${complete_warning};${complete_critical};0 'stanzas'=${nb_stanzas};;;0"
prefixe="pgBackRest"
texte_ok=$(printf '%s / ' "${resume[@]}")
texte_ok=${texte_ok% / }
(( verifier_archive == 1 )) && texte_ok+=", archivage vérifié"

if (( etat != OK )); then
    etiquette="WARNING"
    (( etat == CRITICAL )) && etiquette="CRITICAL"
    (( etat == UNKNOWN )) && etiquette="UNKNOWN"
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "${etiquette} - ${prefixe} : ${detail% / } | ${perfdata}"
    exit $etat
fi
echo "OK - ${prefixe} : ${texte_ok} | ${perfdata}"
exit $OK
