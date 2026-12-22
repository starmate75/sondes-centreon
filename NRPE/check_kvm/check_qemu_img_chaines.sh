#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_qemu_img_chaines.sh
# Description : Contrôle les chaînes d'images (recouvrement → fond → fond…)
#               des disques des domaines libvirt : fond disparu, chaîne trop
#               longue, format de fond non déclaré, fond partagé ouvert en
#               écriture par un autre domaine, fond modifié après la création
#               de son recouvrement
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_qemu_img_chaines.sh [-U <uri>] [-d <regex>]
#               [-x <regex>] [-w <niveaux>] [-c <niveaux>] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, en root (sudo) : les images
# appartiennent à l'utilisateur de QEMU, souvent en mode 0600.
#
# Un recouvrement qcow2 n'enregistre que les blocs modifiés ; le reste se
# lit dans son fond. Les clones liés et les instantanés externes empilent
# ces couches. Trois pannes en découlent, toutes silencieuses tant que le
# domaine tourne :
#   - un fond déplacé ou supprimé (« ménage » dans le pool) : le domaine
#     garde son descripteur ouvert et continue, puis ne redémarre plus ;
#   - un fond modifié (démarré seul, monté, réparé) après la création de
#     ses recouvrements : ceux-ci lisent désormais des blocs qui ne sont
#     plus les leurs, et les systèmes de fichiers des invités se corrompent ;
#   - une chaîne de quinze instantanés jamais fusionnés : chaque lecture
#     traverse quinze tables, les performances s'effondrent.
#
# Contrôles, par disque de chaque domaine (définition vivante si actif) :
#   - fond introuvable ou illisible                       → CRITICAL
#   - fond utilisé comme image active par un autre domaine → CRITICAL
#   - fond modifié plus d'une minute après la création d'un
#     recouvrement qui en dépend                          → CRITICAL
#     (sauf fusion intermédiaire, reconnue au changement de fond du
#     recouvrement entre deux contrôles, ou travail de bloc en cours)
#   - profondeur de chaîne ≥ -w / -c niveaux (défaut 5 / 10)
#   - format d'un fond non déclaré dans son recouvrement (libvirt refuse
#     de démarrer le domaine, ou QEMU devine le format)   → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Clones liés sur image maître, chaînes courtes attendues :
#   sudo ./check_qemu_img_chaines.sh -w 3 -c 6
#
#   --- Intégration NRPE ---
#   command[check_qemu_img_chaines]=sudo /usr/lib/nagios/plugins/check_qemu_img_chaines.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_qemu_img_chaines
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
niveaux_warning=5
niveaux_critical=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -w  Profondeur de chaîne avant WARNING, en niveaux de fond (défaut 5)
  -c  Profondeur de chaîne avant CRITICAL, en niveaux de fond (défaut 10)
AIDE
}

while getopts "U:d:x:t:w:c:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        w) niveaux_warning="$OPTARG" ;;
        c) niveaux_critical="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

(( EUID == 0 )) || { echo "UNKNOWN - Lancer en root (sudo) : images des domaines illisibles"; exit $UNKNOWN; }
command -v qemu-img >/dev/null 2>&1 || { echo "UNKNOWN - qemu-img introuvable"; exit $UNKNOWN; }
command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq introuvable"; exit $UNKNOWN; }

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

fichier_etat="/var/tmp/check_qemu_img_chaines_$(tr -c 'a-zA-Z0-9' '_' <<< "$uri").etat"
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

# Chemin absolu d'un fond, relatif au répertoire de son recouvrement
resoudre() {
    local fond=$1 recouvrement=$2
    [[ "$fond" == /* ]] && { echo "$fond"; return; }
    echo "$(dirname -- "$recouvrement")/${fond}"
}

choisir_domaines tous
vs actifs list --name

# Première passe : images actives de chaque domaine (écrites par lui)
declare -A active_de=()
declare -a disques_a_voir=()
for dom in "${domaines[@]}"; do
    if grep -qxF -- "$dom" <<< "$actifs"; then
        vs_doux liste domblklist "$dom" --details || { illisible "$dom" "$liste"; continue; }
    else
        vs_doux liste domblklist "$dom" --details --inactive || { illisible "$dom" "$liste"; continue; }
    fi
    while read -r type peripherique cible source; do
        [[ "$type" == "file" && "$peripherique" == "disk" && -n "$source" ]] || continue
        active_de[$source]=$dom
        disques_a_voir+=("${dom}${SEP}${cible}${SEP}${source}")
    done <<< "$liste"
done

nb_disques=0; pire=0; pire_nom=""
for entree in "${disques_a_voir[@]}"; do
    IFS="$SEP" read -r dom cible source <<< "$entree"
    nom="${dom}/${cible}"
    [[ -e "$source" ]] || continue
    nb_disques=$(( nb_disques + 1 ))
    # Parcours maillon par maillon : qemu-img --backing-chain échoue en
    # entier au premier fond manquant sans dire lequel
    courant=$source; profondeur=0
    travail_bloc=0
    if grep -qxF -- "$dom" <<< "$actifs" && vs_doux job blockjob "$dom" "$cible" --raw && [[ "$job" == *"type="* ]]; then
        travail_bloc=1
    fi
    while :; do
        info=$(timeout -k 5 "$delai" qemu-img info -U --output=json -- "$courant" 2>&1)
        if [[ "$info" != "{"* ]]; then
            signaler $CRITICAL "${nom} : image ${courant} illisible ($(head -1 <<< "$info" | sed 's/^qemu-img: //' | cut -c1-100))"
            break
        fi
        fond=$(jq -r '."backing-filename" // empty' <<< "$info")
        [[ -z "$fond" ]] && break
        [[ "$fond" == *:* && "$fond" != /* ]] && break   # fond réseau (rbd:, nbd:…)
        format_fond=$(jq -r '."backing-filename-format" // empty' <<< "$info")
        chemin=$(resoudre "$fond" "$courant")
        profondeur=$(( profondeur + 1 ))
        if [[ ! -e "$chemin" ]]; then
            if grep -qxF -- "$dom" <<< "$actifs"; then
                signaler $CRITICAL "${nom} : fond ${chemin} introuvable, le domaine tourne sur un fichier supprimé et ne redémarrera pas"
            else
                signaler $CRITICAL "${nom} : fond ${chemin} introuvable, le domaine ne démarre plus"
            fi
            break
        fi
        [[ -z "$format_fond" ]] && signaler $WARNING "${nom} : format du fond ${chemin} non déclaré dans $(basename -- "$courant") (qemu-img rebase -F)"
        autre=${active_de[$chemin]:-}
        [[ -n "$autre" && "$autre" != "$dom" ]] && signaler $CRITICAL "${nom} : son fond ${chemin} est l'image active de ${autre}, qui l'écrit"
        naissance=$(stat -c '%W' -- "$courant" 2>/dev/null)
        modif_fond=$(stat -c '%Y' -- "$chemin" 2>/dev/null)
        # Fusion intermédiaire (blockcommit sans --active) : le fond a été
        # écrit légitimement et le recouvrement repointé vers lui. Un fond
        # qui change d'un contrôle à l'autre signe cette fusion : sa date
        # est alors acceptée comme nouvelle référence.
        cle=$(tr -c 'a-zA-Z0-9/._-' '_' <<< "$courant")
        accepte=${ancien["accepte:${cle}"]:-0}
        precedent=${ancien["fond:${cle}"]:-}
        [[ -n "$precedent" && "$precedent" != "$(tr -c 'a-zA-Z0-9/._-' '_' <<< "$chemin")" ]] && accepte=$modif_fond
        (( travail_bloc )) && accepte=$modif_fond
        nouveau["fond:${cle}"]=$(tr -c 'a-zA-Z0-9/._-' '_' <<< "$chemin")
        (( accepte > 0 )) && nouveau["accepte:${cle}"]=$accepte
        [[ "$naissance" =~ ^[0-9]+$ ]] || naissance=0
        reference=$(( naissance > accepte ? naissance : accepte ))
        if (( naissance > 0 && modif_fond > reference + 60 )); then
            signaler $CRITICAL "${nom} : fond $(basename -- "$chemin") modifié le $(date -d "@${modif_fond}" '+%F %H:%M'), après la création de $(basename -- "$courant") : données du recouvrement incohérentes"
        fi
        courant=$chemin
        (( profondeur > 64 )) && { signaler $CRITICAL "${nom} : chaîne de fonds circulaire ou de plus de 64 niveaux"; break; }
    done
    (( profondeur > pire )) && { pire=$profondeur; pire_nom=$nom; }
    if (( profondeur >= niveaux_critical )); then
        signaler $CRITICAL "${nom} : chaîne de ${profondeur} fonds (fusion à prévoir : virsh blockcommit / blockpull)"
    elif (( profondeur >= niveaux_warning )); then
        signaler $WARNING "${nom} : chaîne de ${profondeur} fonds (fusion à prévoir : virsh blockcommit / blockpull)"
    fi
done

ecrire_etat

prefixe="Chaînes d'images QEMU ${uri}"
perfdata="'disques'=${nb_disques};;;0 'profondeur_max'=${pire};${niveaux_warning};${niveaux_critical};0"
texte_ok="${nb_disques} disque(s), chaînes complètes et cohérentes, la plus longue : ${pire} fond(s)${pire_nom:+ (${pire_nom})}"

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
