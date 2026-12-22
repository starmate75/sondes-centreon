#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_jobs.sh
# Description : Surveille les travaux en cours des domaines libvirt :
#               sauvegardes, migrations, sauvegardes d'état, copies, commits
#               et tirages de blocs ; travaux trop longs, figés, migration
#               qui ne converge pas, miroir prêt qui attend son pivot
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_libvirt_jobs.sh [-U <uri>] [-d <regex>] [-x <regex>]
#               [-w <min>] [-c <min>] [-i <itérations>] [-r <min>]
#               [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# Les travaux qui posent problème ne finissent pas en erreur : ils ne
# finissent pas. Une sauvegarde en mode pull dont le client est mort garde le
# domaine sous travail (plus de migration, plus d'autre sauvegarde) et sa
# zone de travail grossit. Un commit actif arrivé à 100 % attend un pivot que
# personne ne fera : le domaine continue d'écrire dans le recouvrement. Une
# migration dont l'invité salit sa mémoire plus vite que le réseau ne la
# copie tourne sans fin.
#
# Contrôles, par domaine actif :
#   - travail de domaine (sauvegarde, migration, sauvegarde d'état, vidage)
#     en cours depuis ≥ -w / -c minutes (défaut 240 / 720)
#   - travail borné dont les données traitées n'ont pas bougé depuis le
#     contrôle précédent                               → WARNING (figé)
#   - migration à ≥ -i itérations (défaut 30) dont la mémoire restante ne
#     baisse pas                                       → CRITICAL (ne converge pas)
#   - travail de bloc (copie, commit, tirage) dont la progression n'a pas
#     bougé depuis le contrôle précédent               → WARNING
#   (un blocage ne se juge qu'à deux minutes d'écart au moins : QEMU avance
#   par paquets, une copie bridée reste immobile plusieurs secondes)
#   - miroir prêt (ready) depuis ≥ -r minutes (défaut 60) sans pivot ni
#     abandon                                          → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Sauvegardes nocturnes de huit heures au plus :
#   ./check_libvirt_jobs.sh -w 480 -c 600
#
#   --- Intégration NRPE ---
#   command[check_libvirt_jobs]=/usr/lib/nagios/plugins/check_libvirt_jobs.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_jobs
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

uri="qemu:///system"
filtre=""
exclusion=""
delai=20
minutes_warning=240
minutes_critical=720
iterations_max=30
minutes_pret=60

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -w  Durée d'un travail de domaine avant WARNING, en minutes (défaut 240)
  -c  Durée d'un travail de domaine avant CRITICAL, en minutes (défaut 720)
  -i  Itérations d'une migration au-delà desquelles juger sa convergence (défaut 30)
  -r  Durée d'un miroir prêt sans pivot avant WARNING, en minutes (défaut 60)
AIDE
}

while getopts "U:d:x:t:w:c:i:r:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        w) minutes_warning="$OPTARG" ;;
        c) minutes_critical="$OPTARG" ;;
        i) iterations_max="$OPTARG" ;;
        r) minutes_pret="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v virsh >/dev/null 2>&1 || { echo "UNKNOWN - virsh introuvable (paquet libvirt-clients)"; exit $UNKNOWN; }
prefixe="libvirt ${uri}"

# Lance virsh et range sa sortie dans la variable nommée $1 ; appelée hors
# sous-shell pour que son exit termine la sonde quand le démon ne répond pas.
# LC_ALL=C.UTF-8 : virsh traduit états et messages, la sonde lit l'anglais ;
# UTF-8 et non C, sans quoi virsh mutile les noms accentués (\xff)
vs() {
    local _vs_var=$1 _vs_sortie _vs_rc
    shift
    _vs_sortie=$(LC_ALL=C.UTF-8 timeout -k 5 "$delai" virsh -q -c "$uri" "$@" 2>&1)
    _vs_rc=$?
    if (( _vs_rc == 124 || _vs_rc == 137 )); then
        echo "CRITICAL - ${prefixe} : virsh $1 sans réponse en ${delai} s (démon libvirt bloqué)"
        exit $CRITICAL
    elif (( _vs_rc != 0 )); then
        echo "CRITICAL - ${prefixe} : virsh $1 en échec ($(grep -m1 . <<< "$_vs_sortie" | sed -E 's/^error: *//' | cut -c1-160))"
        exit $CRITICAL
    fi
    printf -v "$_vs_var" '%s' "$_vs_sortie"
}

# (variables internes préfixées : « local sortie » masquerait la variable
# du même nom de l'appelant, et printf -v écrirait dans la copie locale)

# Variante non fatale, pour une commande propre à un domaine : sortie dans
# la variable nommée $1, code retour de virsh rendu (124 = délai dépassé)
vs_doux() {
    local _vs_var=$1 _vs_sortie _vs_rc
    shift
    _vs_sortie=$(LC_ALL=C.UTF-8 timeout -k 5 "$delai" virsh -q -c "$uri" "$@" 2>&1)
    _vs_rc=$?
    printf -v "$_vs_var" '%s' "$_vs_sortie"
    return $_vs_rc
}

# Première ligne d'un message d'erreur virsh, sans le préfixe « error: »
erreur_virsh() {
    grep -m1 . <<< "$1" | sed -E 's/^error: *//' | cut -c1-160
}

# Remplit le tableau « domaines » : domaines actifs ($1 = actifs) ou tous
# ($1 = tous), filtrés par l'expression -d et l'exclusion -x
choisir_domaines() {
    local _liste _nom
    if [[ "$1" == "tous" ]]; then
        vs _liste list --all --name
    else
        vs _liste list --name
    fi
    domaines=()
    while IFS= read -r _nom; do
        [[ -z "$_nom" ]] && continue
        [[ -n "$filtre" && ! "$_nom" =~ $filtre ]] && continue
        [[ -n "$exclusion" && "$_nom" =~ $exclusion ]] && continue
        domaines+=("$_nom")
    done <<< "$_liste"
}

# Lit « domstats » (format clé=valeur, non traduit) dans le tableau
# associatif « stats », indexé « domaine:clé »
lire_domstats() {
    local _ds_sortie _ds_ligne _ds_dom=""
    vs _ds_sortie domstats "$@" "${domaines[@]}"
    while IFS= read -r _ds_ligne; do
        if [[ "$_ds_ligne" =~ ^Domain:\ \'(.*)\'$ ]]; then
            _ds_dom=${BASH_REMATCH[1]}
        elif [[ "$_ds_ligne" =~ ^[[:space:]]+([^=]+)=(.*)$ ]]; then
            stats["${_ds_dom}:${BASH_REMATCH[1]}"]=${BASH_REMATCH[2]}
        fi
    done <<< "$_ds_sortie"
}
etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    if (( $1 == UNKNOWN )); then
        (( etat == OK )) && etat=$UNKNOWN
    elif (( etat == UNKNOWN || $1 > etat )); then
        etat=$1
    fi
    problemes+=("$2")
}

# Domaine illisible : signalé, sauf s'il vient de s'arrêter ou de disparaître
illisible() {
    grep -qiE 'domain is not running|failed to get domain|domain not found|no domain with' <<< "$2" && return
    signaler $UNKNOWN "${1} illisible ($(erreur_virsh "${2:-pas de réponse de libvirt}"))"
}

fichier_etat="/var/tmp/check_libvirt_jobs_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "$uri").etat"
# Relevé précédent (compteurs cumulés) : « clé valeur » par ligne, la clé
# _horodatage donnant l'instant du relevé
declare -A ancien=() nouveau=()
[[ -r "$fichier_etat" ]] && while read -r cle valeur; do [[ -n "$cle" ]] && ancien[$cle]=$valeur; done < "$fichier_etat"
maintenant=$(date +%s)
ecart=0
[[ "${ancien[_horodatage]:-}" =~ ^[0-9]+$ ]] && ecart=$((maintenant - ancien[_horodatage]))

# Enregistre le relevé courant pour le contrôle suivant
ecrire_etat() {
    local cle
    nouveau[_horodatage]=$maintenant
    for cle in "${!nouveau[@]}"; do printf '%s %s\n' "$cle" "${nouveau[$cle]}"; done > "${fichier_etat}.$$" 2>/dev/null && mv -f "${fichier_etat}.$$" "$fichier_etat" 2>/dev/null
}

# Différence d'un compteur depuis le relevé précédent, rangée dans la
# variable nommée $1 (vide si inconnue, ou si le compteur est revenu en
# arrière : domaine redémarré) ; hors sous-shell pour garder « nouveau »
delta() {
    local _d_var=$1 _d_cle=$2 _d_val=$3
    nouveau[$_d_cle]=$_d_val
    printf -v "$_d_var" '%s' ""
    [[ -z "${ancien[$_d_cle]:-}" ]] && return 0
    (( _d_val >= ancien[$_d_cle] )) && printf -v "$_d_var" '%s' $((_d_val - ancien[$_d_cle]))
    return 0
}

# Champ « Clé: valeur » de domjobinfo, unité comprise
champ() { awk -F': +' -v c="$1" '$1 == c { sub(/^ +/, "", $2); sub(/ +$/, "", $2); print $2; exit }' <<< "$info"; }
# Taille « 1.234 GiB » en octets
octets() { LC_ALL=C awk '{ v = $1; u = $2; m = 1
    if (u ~ /^KiB/) m = 1024; else if (u ~ /^MiB/) m = 1048576; else if (u ~ /^GiB/) m = 1073741824; else if (u ~ /^TiB/) m = 1099511627776
    printf "%d", v * m }' <<< "$1"; }

choisir_domaines actifs
nb_travaux=0; nb_blocs=0; resume=()
for dom in "${domaines[@]}"; do
    vs_doux info domjobinfo "$dom" || { illisible "$dom" "$info"; continue; }
    type=$(champ "Job type")
    if [[ -n "$type" && "$type" != "None" ]]; then
        nb_travaux=$(( nb_travaux + 1 ))
        operation=$(champ "Operation"); operation=${operation:-inconnue}
        ms=$(champ "Time elapsed" | grep -oE '^[0-9]+')
        minutes=$(( ${ms:-0} / 60000 ))
        resume+=("${dom} : ${operation} depuis ${minutes} min")
        if (( minutes >= minutes_critical )); then
            signaler $CRITICAL "${dom} : ${operation} en cours depuis ${minutes} min"
        elif (( minutes >= minutes_warning )); then
            signaler $WARNING "${dom} : ${operation} en cours depuis ${minutes} min"
        fi
        traite=$(champ "Data processed")
        if [[ "$type" == "Bounded" && -n "$traite" ]]; then
            o=$(octets "$traite")
            precedent=${ancien["travail:${dom}"]:-}
            nouveau["travail:${dom}"]=$o
            (( ecart >= 120 )) && [[ "$precedent" == "$o" ]] && signaler $WARNING "${dom} : ${operation} figée, ${traite} traités comme au contrôle précédent"
        fi
        if [[ "$operation" == *"migration"* ]]; then
            iteration=$(champ "Iteration"); iteration=${iteration:-0}
            reste=$(octets "$(champ "Memory remaining")")
            precedent=${ancien["migration:${dom}"]:-}
            nouveau["migration:${dom}"]=$reste
            if (( iteration >= iterations_max )) && [[ -n "$precedent" ]] && (( reste >= precedent )); then
                signaler $CRITICAL "${dom} : migration qui ne converge pas (${iteration} itérations, $(champ "Memory remaining") restants, invité qui salit $(champ "Dirty rate") pour un débit de $(champ "Memory bandwidth"))"
            fi
        fi
    fi

    # Travaux de bloc : un par disque au plus, miroir prêt lu dans le XML vivant
    vs_doux xml dumpxml "$dom" || { illisible "$dom" "$xml"; continue; }
    while IFS= read -r disque; do
        [[ -z "$disque" ]] && continue
        vs_doux brut blockjob "$dom" "$disque" --raw || continue
        [[ "$brut" == *"type="* ]] || continue
        # Sauvegarde : déjà suivie comme travail de domaine
        [[ "$brut" == *"type=Backup"* ]] && continue
        nb_blocs=$(( nb_blocs + 1 ))
        type_bloc=$(grep -oE 'type=[^=]*$|type=.*' <<< "$brut" | head -1 | sed 's/^type=//')
        cur=$(grep -oE 'cur=[0-9]+' <<< "$brut" | cut -d= -f2)
        fin=$(grep -oE 'end=[0-9]+' <<< "$brut" | cut -d= -f2)
        pct=$(( ${fin:-0} > 0 ? ${cur:-0} * 100 / fin : 0 ))
        resume+=("${dom}/${disque} : ${type_bloc} ${pct} %")
        cle="bloc:${dom}:${disque}"
        precedent=${ancien[$cle]:-}
        nouveau[$cle]=${cur:-0}
        (( ecart >= 120 && ${cur:-0} < ${fin:-0} )) && [[ "$precedent" == "${cur:-0}" ]] && signaler $WARNING "${dom}/${disque} : ${type_bloc} figé à ${pct} % depuis le contrôle précédent"
    done < <(tr -d '\n' <<< "$xml" | sed 's#</disk>#</disk>\n#g' | grep -E "<disk [^>]*device=['\"]disk['\"]" | grep -oE "<target dev=['\"][^'\"]+" | sed -E "s/<target dev=['\"]//")
    while IFS= read -r disque; do
        [[ -z "$disque" ]] && continue
        cle="pret:${dom}:${disque}"
        depuis=${ancien[$cle]:-$maintenant}
        nouveau[$cle]=$depuis
        attente=$(( (maintenant - depuis) / 60 ))
        (( attente >= minutes_pret )) && signaler $WARNING "${dom}/${disque} : miroir prêt depuis ${attente} min, ni pivot ni abandon (blockjob --pivot ou --abort)"
    done < <(tr -d '\n' <<< "$xml" | sed 's#</disk>#</disk>\n#g' | grep -E "<mirror [^>]*ready=['\"]yes['\"]" | grep -oE "<target dev=['\"][^'\"]+" | sed -E "s/<target dev=['\"]//")
done
ecrire_etat

prefixe="Travaux libvirt ${uri}"
perfdata="'travaux_domaine'=${nb_travaux};;;0 'travaux_bloc'=${nb_blocs};;;0"
if (( ${#resume[@]} == 0 )); then
    texte_ok="aucun travail en cours sur ${#domaines[@]} domaine(s) actif(s)"
else
    texte_ok=$(printf '%s / ' "${resume[@]}"); texte_ok="en cours : ${texte_ok% / }"
fi

if (( etat != OK )); then
    etiquette="WARNING"
    (( etat == CRITICAL )) && etiquette="CRITICAL"
    (( etat == UNKNOWN )) && etiquette="UNKNOWN"
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "${etiquette} - ${prefixe} : ${detail% / }${perfdata:+ | ${perfdata}}"
    exit $etat
fi
echo "OK - ${prefixe} : ${texte_ok}${perfdata:+ | ${perfdata}}"
exit $OK
