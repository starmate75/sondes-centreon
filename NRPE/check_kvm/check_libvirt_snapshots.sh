#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_snapshots.sh
# Description : Repère les instantanés (snapshots) libvirt oubliés : âge du
#               plus ancien, nombre par domaine, fichiers de recouvrement
#               externes disparus et chaînes qcow2 qui s'allongent
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_libvirt_snapshots.sh [-U <uri>] [-d <regex>]
#               [-x <regex>] [-w <jours>] [-c <jours>] [-n <nombre>]
#               [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
# Existence des fichiers externes : root (sudo) si les images ne sont pas
# lisibles par le compte de supervision.
#
# Un instantané n'est pas une sauvegarde, et il coûte tant qu'il existe :
# un instantané externe fait écrire le domaine dans un fichier de
# recouvrement qui grossit sans limite, chaque lecture traverse la chaîne ;
# un instantané interne fige des blocs dans l'image qcow2. Celui « d'avant la
# mise à jour », jamais supprimé, finit par remplir le stockage des mois
# plus tard.
#
# Contrôles, par domaine (actifs et arrêtés) :
#   - plus ancien instantané ≥ -w / -c jours (défaut 7 / 30)
#   - nombre d'instantanés ≥ -n (défaut 10)        → WARNING
#   - fichier de recouvrement d'un instantané externe disparu → CRITICAL
#     (retour à cet instantané impossible, métadonnées orphelines)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Instantanés tolérés deux semaines :
#   ./check_libvirt_snapshots.sh -w 14 -c 45
#
#   --- Intégration NRPE ---
#   command[check_libvirt_snapshots]=/usr/lib/nagios/plugins/check_libvirt_snapshots.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_snapshots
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
jours_warning=7
jours_critical=30
nombre_max=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -w  Âge du plus ancien instantané avant WARNING, en jours (défaut 7)
  -c  Âge du plus ancien instantané avant CRITICAL, en jours (défaut 30)
  -n  Nombre d'instantanés d'un domaine avant WARNING (défaut 10)
AIDE
}

while getopts "U:d:x:t:w:c:n:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        w) jours_warning="$OPTARG" ;;
        c) jours_critical="$OPTARG" ;;
        n) nombre_max="$OPTARG" ;;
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
# Valeur d'un attribut dans la première balise <balise ...> d'un extrait XML
attribut_xml() {
    local xml=$1 balise=$2 nom=$3
    grep -oE "<${balise}( [^>]*)?/?>" <<< "$xml" | head -1 | grep -oE " ${nom}=['\"][^'\"]*['\"]" | head -1 | sed -E "s/^ ${nom}=['\"]//; s/['\"]$//"
}

# Contenu texte de la première balise <balise>…</balise> d'un extrait XML
texte_xml() {
    grep -oE "<${2}( [^>]*)?>[^<]*</${2}>" <<< "$1" | head -1 | sed -E 's/^<[^>]*>//; s/<[^>]*>$//'
}

# Convertit une quantité libvirt (valeur + unité) en Kio
en_kio() {
    local valeur=$1 unite=${2:-KiB}
    case $unite in
        b|bytes) echo $((valeur / 1024)) ;;
        k|KiB) echo "$valeur" ;;
        KB) echo $((valeur * 1000 / 1024)) ;;
        M|MiB) echo $((valeur * 1024)) ;;
        MB) echo $((valeur * 1000000 / 1024)) ;;
        G|GiB) echo $((valeur * 1048576)) ;;
        GB) echo $((valeur * 1000000000 / 1024)) ;;
        T|TiB) echo $((valeur * 1073741824)) ;;
        *) echo "$valeur" ;;
    esac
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

maintenant=$(date +%s)
choisir_domaines tous
total=0; doms_avec=0; plus_vieux=0; plus_vieux_nom=""
for dom in "${domaines[@]}"; do
    vs_doux noms snapshot-list "$dom" --name || { illisible "$dom" "$noms"; continue; }
    nb=0; age_max=0; nom_max=""
    while IFS= read -r snap; do
        [[ -z "$snap" ]] && continue
        nb=$(( nb + 1 ))
        vs_doux xml snapshot-dumpxml "$dom" "$snap" || continue
        cree=$(texte_xml "$xml" creationTime)
        if [[ "$cree" =~ ^[0-9]+$ ]]; then
            age=$(( (maintenant - cree) / 86400 ))
            (( age >= age_max )) && { age_max=$age; nom_max=$snap; }
        fi
        # Disques externes de l'instantané : section <disks> seulement (la
        # copie de la définition du domaine qui suit cite les anciens fichiers)
        while IFS= read -r fichier; do
            [[ -z "$fichier" ]] && continue
            [[ -e "$fichier" ]] && continue
            [[ -r "$(dirname "$fichier")" ]] || continue
            signaler $CRITICAL "${dom} : instantané ${snap}, fichier ${fichier} disparu"
        done < <(sed -n '/<disks>/,/<\/disks>/p' <<< "$xml" | grep -oE "<source file=['\"][^'\"]+" | sed -E "s/^<source file=['\"]//")
    done <<< "$noms"
    (( nb == 0 )) && continue
    doms_avec=$(( doms_avec + 1 ))
    total=$(( total + nb ))
    (( age_max >= plus_vieux )) && { plus_vieux=$age_max; plus_vieux_nom="${dom}/${nom_max}"; }
    if (( age_max >= jours_critical )); then
        signaler $CRITICAL "${dom} : instantané ${nom_max} vieux de ${age_max} jours (${nb} au total)"
    elif (( age_max >= jours_warning )); then
        signaler $WARNING "${dom} : instantané ${nom_max} vieux de ${age_max} jours (${nb} au total)"
    fi
    (( nb >= nombre_max )) && signaler $WARNING "${dom} : ${nb} instantanés"
done

prefixe="Instantanés libvirt ${uri}"
perfdata="'instantanes'=${total};;;0 'domaines_avec_instantanes'=${doms_avec};;;0 'plus_ancien'=${plus_vieux}d;${jours_warning};${jours_critical};0"
if (( total == 0 )); then
    texte_ok="aucun instantané sur ${#domaines[@]} domaine(s)"
else
    texte_ok="${total} instantané(s) sur ${doms_avec} domaine(s), le plus ancien de ${plus_vieux} jour(s) (${plus_vieux_nom})"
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
