#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_qemu_binaire_obsolete.sh
# Description : Repère les domaines dont le processus QEMU tourne encore sur
#               un exécutable ou des bibliothèques remplacés par une mise à
#               jour : correctifs de sécurité installés mais pas appliqués
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_qemu_binaire_obsolete.sh [-U <uri>] [-d <regex>]
#               [-x <regex>] [-w <jours>] [-c <jours>] [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, en root (sudo) : les processus
# QEMU appartiennent à l'utilisateur de libvirt, leur /proc n'est lisible
# que par lui et par root.
#
# Mettre à jour QEMU ne change rien aux domaines qui tournent : chacun garde
# en mémoire l'ancien binaire, faille comprise, jusqu'à son arrêt complet
# (un redémarrage depuis l'invité ne suffit pas, le processus reste le
# même) ou sa migration vers un QEMU neuf. Sur un hôte dont les domaines ne
# s'arrêtent jamais, le correctif peut attendre des mois sans que rien ne
# le signale. Même chose pour les bibliothèques chargées (glibc, OpenSSL,
# gnutls, librbd, libiscsi…).
#
# Contrôles, par domaine actif :
#   - exécutable QEMU supprimé ou remplacé sur le disque
#   - bibliothèque partagée chargée supprimée ou remplacée
#   État depuis moins de -c jours (défaut 14) → WARNING au-delà de -w jours
#   (défaut 0, dès la mise à jour), puis → CRITICAL. La date de la première
#   détection est conservée d'un contrôle à l'autre.
# Mémoire partagée, memfd et pages énormes, supprimés par nature, sont ignorés.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Une semaine de tolérance avant WARNING, un mois avant CRITICAL :
#   sudo ./check_qemu_binaire_obsolete.sh -w 7 -c 30
#
#   --- Intégration NRPE ---
#   command[check_qemu_binaire_obsolete]=sudo /usr/lib/nagios/plugins/check_qemu_binaire_obsolete.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_qemu_binaire_obsolete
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
jours_warning=0
jours_critical=14

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -w  Jours depuis la mise à jour avant WARNING (défaut 0)
  -c  Jours depuis la mise à jour avant CRITICAL (défaut 14)
AIDE
}

while getopts "U:d:x:t:w:c:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        w) jours_warning="$OPTARG" ;;
        c) jours_critical="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

(( EUID == 0 )) || { echo "UNKNOWN - Lancer en root (sudo) : /proc des processus QEMU illisible"; exit $UNKNOWN; }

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
# PID du processus QEMU d'un domaine, retrouvé par « -name guest=<nom>, » de
# sa ligne de commande (le fichier .pid de libvirt n'est lisible que par root)
pid_qemu() {
    local _motif
    _motif=$(sed 's/[][\.*^$+?(){}|/]/\\&/g' <<< "$1")
    pgrep -f -- "-name guest=${_motif//,/,,}(,| |$)" | head -1
}
etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

fichier_etat="/var/tmp/check_qemu_binaire_obsolete_$(tr -c 'a-zA-Z0-9' '_' <<< "$uri").etat"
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

choisir_domaines actifs
nb_obsoletes=0; plus_vieux=0
for dom in "${domaines[@]}"; do
    pid=$(pid_qemu "$dom")
    [[ -z "$pid" ]] && continue
    remplaces=()
    exe=$(readlink "/proc/${pid}/exe" 2>/dev/null)
    [[ "$exe" == *" (deleted)" ]] && remplaces+=("$(basename "${exe% (deleted)}")")
    while IFS= read -r f; do
        [[ -n "$f" ]] && remplaces+=("$(basename "$f")")
    done < <(awk '$NF == "(deleted)" && $6 ~ /^\/(usr|lib|lib64|opt|bin|sbin)\// && $6 !~ /^\/usr\/(share\/)?hugepages/ { print $6 }' "/proc/${pid}/maps" 2>/dev/null | grep -vF -- "${exe% (deleted)}" | sort -u)
    (( ${#remplaces[@]} == 0 )) && continue
    nb_obsoletes=$(( nb_obsoletes + 1 ))
    # Clé liée au processus : un domaine redémarré repart de zéro
    cle="obsolete:${dom}:${pid}"
    depuis=${ancien[$cle]:-$maintenant}
    nouveau[$cle]=$depuis
    jours=$(( (maintenant - depuis) / 86400 ))
    (( jours > plus_vieux )) && plus_vieux=$jours
    liste=$(printf '%s, ' "${remplaces[@]:0:4}"); liste=${liste%, }
    (( ${#remplaces[@]} > 4 )) && liste+=" et $(( ${#remplaces[@]} - 4 )) autre(s)"
    texte="${dom} tourne sur des fichiers remplacés par une mise à jour (${liste}), depuis ${jours} jour(s) : arrêt complet ou migration à prévoir"
    if (( jours >= jours_critical )); then
        signaler $CRITICAL "$texte"
    elif (( jours >= jours_warning )); then
        signaler $WARNING "$texte"
    fi
done
ecrire_etat

prefixe="Binaires QEMU ${uri}"
perfdata="'domaines_obsoletes'=${nb_obsoletes};;;0;${#domaines[@]} 'anciennete_max'=${plus_vieux}d;${jours_warning};${jours_critical};0"
texte_ok="${#domaines[@]} domaine(s) actif(s), tous sur l'exécutable et les bibliothèques installés"
(( nb_obsoletes > 0 )) && texte_ok="${nb_obsoletes} domaine(s) sur des fichiers remplacés depuis moins de ${jours_warning} jour(s), toléré"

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
