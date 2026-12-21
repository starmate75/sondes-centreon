#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_memcached.sh
# Description : Supervise un serveur Memcached par son protocole texte, sans
#               client à installer : occupation de la mémoire, évictions et
#               taux de succès entre deux contrôles, connexions par rapport
#               au maximum et connexions refusées
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_bdd_memcached.sh <hote> [-p <port>] [-e <evictions/min>]
#               [-E <evictions/min>] [-s <%>] [-o <%>] [-O <%>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Memcached ne tombe presque jamais ; il se dégrade. Plein, il évince les
# objets les plus anciens pour faire de la place : l'application ne voit
# rien, mais chaque objet évincé redevient une requête vers la base. Au
# maximum de connexions (-c, 1024 par défaut), il cesse d'accepter de
# nouveaux clients (listen_disabled_num augmente) et les applications
# reçoivent des délais d'attente.
#
# Contrôles, jugés sur l'intervalle depuis le relevé précédent (fichier
# d'état ; le premier passage n'enregistre que la référence) :
#   - évictions ≥ -e / -E par minute     (défaut 100 / 1000)
#   - taux de succès des get < -s %      (désactivé par défaut : il dépend
#     de l'application ; la perfdata suffit au graphe)
#   - connexions ≥ -o / -O % du maximum  (défaut 80 / 95)
#   - connexions refusées (listen_disabled_num) → CRITICAL
#
# Le dialogue passe par /dev/tcp de bash : ni nc ni client memcached à
# installer. Pas d'authentification (SASL n'existe qu'en protocole binaire).
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur local :
#   ./check_bdd_memcached.sh 127.0.0.1
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_memcached.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=11211
evictions_warning=100
evictions_critical=1000
succes_min=""
occupation_warning=80
occupation_critical=95
delai=5

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur (premier argument)
  -p  Port (défaut 11211)
  -e  Évictions par minute avant WARNING (défaut 100)
  -E  Évictions par minute avant CRITICAL (défaut 1000)
  -s  Taux de succès des get sous lequel passer en WARNING, en % (défaut : pas d'alerte)
  -o  Connexions avant WARNING, en % du maximum (défaut 80)
  -O  Connexions avant CRITICAL, en % du maximum (défaut 95)
  -t  Délai maximum en secondes (défaut 5)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:e:E:s:o:O:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        e) evictions_warning="$OPTARG" ;;
        E) evictions_critical="$OPTARG" ;;
        s) succes_min="$OPTARG" ;;
        o) occupation_warning="$OPTARG" ;;
        O) occupation_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Hôte manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'hôte doit être le premier argument)"; exit $UNKNOWN; }

prefixe="Memcached ${hote}:${port}"

# Envoie une commande et lit la réponse jusqu'à END ; le délai couvre la
# connexion et la lecture
interroger() {
    timeout "$delai" bash -c '
        exec 3<>"/dev/tcp/$1/$2" || exit 1
        printf "%s\r\nquit\r\n" "$3" >&3
        while IFS= read -r ligne <&3; do
            ligne=${ligne%$'"'"'\r'"'"'}
            [[ "$ligne" == "END" ]] && break
            printf "%s\n" "$ligne"
        done' _ "$hote" "$port" "$1" 2>/dev/null
}

stats=$(interroger "stats")
grep -q '^STAT uptime ' <<< "$stats" || { echo "CRITICAL - ${prefixe} : pas de réponse à « stats » (service arrêté ou port filtré)"; exit $CRITICAL; }
reglages=$(interroger "stats settings")
valeur() { awk -v n="$1" '$1 == "STAT" && $2 == n { print $3 }' <<< "$2"; }

octets=$(valeur bytes "$stats"); limite=$(valeur limit_maxbytes "$stats")
connexions=$(valeur curr_connections "$stats"); maximum=$(valeur maxconns "$reglages")
evictions=$(valeur evictions "$stats"); refus=$(valeur listen_disabled_num "$stats")
succes=$(valeur get_hits "$stats"); echecs=$(valeur get_misses "$stats")
version=$(valeur version "$stats")

nom_hote=$(tr -c 'A-Za-z0-9._-' '_' <<< "$hote")
fichier_etat="/var/tmp/check_bdd_memcached_$(id -u)_${nom_hote%_}_${port}.etat"
# Lit le relevé précédent (« horodatage valeur… ») puis enregistre le relevé
# courant ; les compteurs PostgreSQL sont cumulés depuis le démarrage ou la
# dernière remise à zéro, seul l'écart entre deux contrôles a un sens
lire_et_enregistrer_etat() {
    etat_precedent=""
    [[ -r "$fichier_etat" ]] && etat_precedent=$(head -1 "$fichier_etat")
    printf '%s\n' "$1" > "${fichier_etat}.$$" 2>/dev/null && mv -f "${fichier_etat}.$$" "$fichier_etat" 2>/dev/null
}
lire_et_enregistrer_etat "$(date +%s) ${evictions} ${succes} ${echecs} ${refus} $(valeur uptime "$stats")"

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

memoire=0
(( limite > 0 )) && memoire=$((octets * 100 / limite))
occupation=0
if [[ "$maximum" =~ ^[0-9]+$ ]] && (( maximum > 0 )); then
    occupation=$((connexions * 100 / maximum))
    if (( occupation >= occupation_critical )); then
        signaler $CRITICAL "${connexions} connexions sur ${maximum} autorisées (${occupation} %)"
    elif (( occupation >= occupation_warning )); then
        signaler $WARNING "${connexions} connexions sur ${maximum} autorisées (${occupation} %)"
    fi
fi

perfdata="'memoire'=${memoire}%;;;0;100 'connexions'=${connexions};;;0;${maximum}"
texte_ok="version ${version}, mémoire ${memoire} % de $((limite / 1048576)) Mo, ${connexions}/${maximum} connexions"
read -r t0 evictions0 succes0 echecs0 refus0 uptime0 <<< "$etat_precedent"
if [[ -n "${uptime0:-}" ]] && (( $(valeur uptime "$stats") >= uptime0 && $(date +%s) > t0 )); then
    duree=$(( $(date +%s) - t0 ))
    (( duree < 1 )) && duree=1
    d_evictions=$((evictions - evictions0)); d_refus=$((refus - refus0))
    d_succes=$((succes - succes0)); d_echecs=$((echecs - echecs0))
    par_minute=$((d_evictions * 60 / duree))
    taux=$(LC_ALL=C awk -v s="$d_succes" -v e="$d_echecs" 'BEGIN { if (s + e > 0) printf "%.1f", s * 100 / (s + e); else print "100.0" }')
    if (( par_minute >= evictions_critical )); then
        signaler $CRITICAL "${par_minute} évictions par minute (mémoire de $((limite / 1048576)) Mo saturée)"
    elif (( par_minute >= evictions_warning )); then
        signaler $WARNING "${par_minute} évictions par minute (mémoire de $((limite / 1048576)) Mo saturée)"
    fi
    (( d_refus > 0 )) && signaler $CRITICAL "${d_refus} refus de connexion depuis le contrôle précédent (maximum de connexions atteint)"
    if [[ -n "$succes_min" ]] && (( d_succes + d_echecs >= 100 )) && LC_ALL=C awk -v v="$taux" -v s="$succes_min" 'BEGIN { exit !(v < s) }'; then
        signaler $WARNING "taux de succès des get ${taux} %"
    fi
    perfdata+=" 'evictions'=${par_minute};${evictions_warning};${evictions_critical};0 'succes'=${taux}%;${succes_min};;0;100"
    texte_ok+=", ${par_minute} éviction(s)/min, succès des get ${taux} %"
else
    texte_ok+=" (référence des compteurs enregistrée)"
fi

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
