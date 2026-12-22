#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_qemu_img_integrite.sh
# Description : Vérifie l'intégrité des images qcow2 des domaines libvirt :
#               drapeau « corrupt » posé par QEMU, métadonnées abîmées ou
#               clusters perdus (qemu-img check, domaines arrêtés seulement),
#               bitmaps de sauvegarde incrémentale laissées ouvertes
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_qemu_img_integrite.sh [-U <uri>] [-d <regex>]
#               [-x <regex>] [-p <Mio>] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, en root (sudo) : les images
# appartiennent à l'utilisateur de QEMU, souvent en mode 0600.
#
# Quand QEMU découvre une incohérence dans les métadonnées d'une image
# qcow2, il pose le drapeau « corrupt » et met l'image en lecture seule :
# le domaine est mis en pause sur erreur d'E/S, et l'image refusera de
# s'ouvrir en écriture tant qu'un « qemu-img check -r » ne l'aura pas
# réparée. Une bitmap restée « in-use » après un arrêt brutal de QEMU sera
# jugée incohérente à la prochaine ouverture et casse la chaîne de
# sauvegarde incrémentale : la prochaine sauvegarde doit
# repartir d'une complète, ce que l'outil de sauvegarde ne dit pas toujours.
#
# « qemu-img check » ne vaut rien sur une image ouverte en écriture : il lit
# des métadonnées en cours de modification et voit des erreurs qui n'en sont
# pas. Il n'est donc lancé que sur les images des domaines arrêtés, et
# seulement quand l'image a changé depuis la dernière vérification (le
# résultat est conservé d'un contrôle à l'autre). Sur les domaines actifs,
# seules les métadonnées d'en-tête sont lues (qemu-img info -U).
#
# Contrôles, par disque qcow2 de chaque domaine :
#   - drapeau corrupt                                     → CRITICAL
#   - domaine arrêté : erreurs de métadonnées (check)     → CRITICAL
#   - domaine arrêté : clusters perdus ≥ -p Mio (défaut 1024) → WARNING
#   - domaine arrêté : bitmap encore marquée in-use (QEMU
#     interrompu sans fermer l'image)                     → WARNING
#     (domaine actif : in-use est l'état normal d'une bitmap ouverte)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Domaines de production seulement :
#   sudo ./check_qemu_img_integrite.sh -d '^prod-'
#
#   --- Intégration NRPE ---
#   command[check_qemu_img_integrite]=sudo /usr/lib/nagios/plugins/check_qemu_img_integrite.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_qemu_img_integrite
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
perdus_max=1024

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -p  Clusters perdus avant WARNING, en Mio (défaut 1024)
AIDE
}

while getopts "U:d:x:t:p:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        p) perdus_max="$OPTARG" ;;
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

fichier_etat="/var/tmp/check_qemu_img_integrite_$(tr -c 'a-zA-Z0-9' '_' <<< "$uri").etat"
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

choisir_domaines tous
vs actifs list --name
nb_images=0; nb_verifiees=0
for dom in "${domaines[@]}"; do
    grep -qxF -- "$dom" <<< "$actifs" && actif=1 || actif=0
    vs_doux disques domblklist "$dom" --details --inactive || { illisible "$dom" "$disques"; continue; }
    while read -r type peripherique cible source; do
        [[ "$type" == "file" && "$peripherique" == "disk" && -f "$source" ]] || continue
        info=$(timeout -k 5 "$delai" qemu-img info -U --output=json -- "$source" 2>/dev/null) || continue
        [[ "$(jq -r '.format' <<< "$info")" == "qcow2" ]] || continue
        nb_images=$(( nb_images + 1 ))
        nom="${dom}/${cible}"
        [[ "$(jq -r '."format-specific".data.corrupt // false' <<< "$info")" == "true" ]] && signaler $CRITICAL "${nom} : image ${source} marquée corrompue par QEMU (lecture seule, qemu-img check -r all domaine arrêté)"
        while IFS="$SEP" read -r bitmap drapeaux; do
            [[ -z "$bitmap" ]] && continue
            (( actif == 0 )) && [[ "$drapeaux" == *in-use* ]] && signaler $WARNING "${nom} : bitmap ${bitmap} encore « in-use » domaine arrêté (QEMU interrompu sans fermer l'image) : elle sera jugée incohérente, la prochaine sauvegarde devra être complète"
        done < <(jq -r --arg s "$SEP" '."format-specific".data.bitmaps // [] | .[] | "\(.name)\($s)\(.flags | join(","))"' <<< "$info")

        (( actif == 1 )) && continue
        # Domaine arrêté : vérification complète, refaite seulement si l'image a changé
        empreinte=$(stat -c '%y_%s' -- "$source" | tr ' ' '_')
        cle="verif:$(tr -c 'a-zA-Z0-9/._-' '_' <<< "$source")"
        precedent=${ancien[$cle]:-}
        if [[ "${precedent%%=*}" == "$empreinte" ]]; then
            resultat=${precedent#*=}
        else
            nb_verifiees=$(( nb_verifiees + 1 ))
            verif=$(timeout -k 5 "$delai" qemu-img check --output=json -- "$source" 2>/dev/null)
            rc=$?
            if (( rc == 124 || rc == 137 )); then
                resultat="delai"
            elif [[ -z "$verif" ]]; then
                resultat="illisible"
            else
                erreurs=$(jq -r '(."corruptions" // 0) + (."check-errors" // 0)' <<< "$verif")
                perdus=$(jq -r '."leaks" // 0' <<< "$verif")
                cluster=$(jq -r '."cluster-size" // 65536' <<< "$info")
                resultat="${erreurs},$(( perdus * cluster / 1048576 ))"
            fi
        fi
        nouveau[$cle]="${empreinte}=${resultat}"
        case $resultat in
            delai) signaler $WARNING "${nom} : qemu-img check plus long que ${delai} s, non conclu" ;;
            illisible) signaler $WARNING "${nom} : qemu-img check impossible sur ${source} (verrou tenu par un autre processus ?)" ;;
            *,*)
                erreurs=${resultat%,*}; perdus_mio=${resultat#*,}
                (( erreurs > 0 )) && signaler $CRITICAL "${nom} : ${erreurs} erreur(s) de métadonnées dans ${source} (qemu-img check -r all avant tout démarrage)"
                (( perdus_mio >= perdus_max )) && signaler $WARNING "${nom} : ${perdus_mio} Mio de clusters perdus dans ${source} (qemu-img check -r leaks)"
                ;;
        esac
    done <<< "$disques"
done
ecrire_etat

prefixe="Intégrité des images QEMU ${uri}"
perfdata="'images_qcow2'=${nb_images};;;0 'verifications'=${nb_verifiees};;;0"
texte_ok="${nb_images} image(s) qcow2 saine(s) sur ${#domaines[@]} domaine(s), ${nb_verifiees} vérification(s) complète(s) ce passage"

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
