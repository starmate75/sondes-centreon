#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_memcached.sh
# Description : Interroge un serveur Memcached : taux de succès du cache,
#               occupation mémoire, évictions et connexions. Un cache qui évince
#               en permanence coûte plus qu'il ne rapporte
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_memcached.sh -m <hit_ratio|memoire|evictions|connexions>
#               [-H <hote>] [-P <port>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly REPERTOIRE_CACHE="/var/cache/centreon"

mode="hit_ratio"
hote="127.0.0.1"
port=11211
seuil_warning=""
seuil_critical=""
libelle="Memcached"
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        hit_ratio  taux de succès du cache, en pourcentage (défaut)
        memoire    occupation mémoire par rapport à la limite, en pourcentage
        evictions  évictions depuis le passage précédent, par seconde
        connexions connexions clientes établies
  -H  Hôte (défaut 127.0.0.1)
  -P  Port (défaut 11211)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

while getopts "m:H:P:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        H) hote="$OPTARG" ;;
        P) port="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

if command -v nc >/dev/null 2>&1; then
    statistiques=$(printf 'stats\r\nquit\r\n' | timeout "$delai" nc -w "$delai" "$hote" "$port" 2>/dev/null)
elif command -v socat >/dev/null 2>&1; then
    statistiques=$(printf 'stats\r\nquit\r\n' | timeout "$delai" socat - "TCP:${hote}:${port}" 2>/dev/null)
else
    echo "UNKNOWN - nc ou socat requis pour interroger Memcached"
    exit $UNKNOWN
fi

[[ -z "$statistiques" ]] && { echo "CRITICAL - ${libelle} : ${hote}:${port} ne répond pas"; exit $CRITICAL; }
grep -q '^STAT ' <<< "$statistiques" || { echo "UNKNOWN - ${libelle} : ${hote}:${port} ne répond pas comme un Memcached (authentification SASL ?)"; exit $UNKNOWN; }

valeur() { echo "$statistiques" | awk -v cle="$1" '$1 == "STAT" && $2 == cle { print $3 }' | tr -d '\r' | head -1; }

case "$mode" in
    hit_ratio)
        [[ -z "$seuil_warning"  ]] && seuil_warning=80
        [[ -z "$seuil_critical" ]] && seuil_critical=50
        succes=$(valeur get_hits)
        echecs=$(valeur get_misses)
        total=$(( ${succes:-0} + ${echecs:-0} ))
        if [[ "$total" -eq 0 ]]; then
            echo "OK - ${libelle} : aucune lecture depuis le démarrage | 'hit_ratio'=100%;${seuil_warning};${seuil_critical};0;100"
            exit $OK
        fi
        taux=$(awk -v s="$succes" -v t="$total" 'BEGIN{ printf "%.1f", s*100/t }')
        perfdata="'hit_ratio'=${taux}%;${seuil_warning};${seuil_critical};0;100 'lectures'=${total};;;0"

        # Un taux BAS traduit un cache inefficace : les seuils sont inversés
        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v <= s) }'; then
            echo "CRITICAL - ${libelle} : ${taux}% de succès sur ${total} lecture(s) | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v <= s) }'; then
            echo "WARNING - ${libelle} : ${taux}% de succès sur ${total} lecture(s) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${taux}% de succès sur ${total} lecture(s) | ${perfdata}"
        exit $OK
        ;;

    memoire)
        [[ -z "$seuil_warning"  ]] && seuil_warning=85
        [[ -z "$seuil_critical" ]] && seuil_critical=95
        utilise=$(valeur bytes)
        limite=$(valeur limit_maxbytes)
        [[ -z "$limite" || "$limite" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : limite mémoire non publiée"; exit $UNKNOWN; }
        taux=$(awk -v u="$utilise" -v l="$limite" 'BEGIN{ printf "%.1f", u*100/l }')
        mo=$(awk -v o="$utilise" 'BEGIN{ printf "%.1f", o/1048576 }')
        limite_mo=$(awk -v o="$limite" 'BEGIN{ printf "%.0f", o/1048576 }')
        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'memoire'=${mo}MB;;;0;${limite_mo}"

        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${mo} Mo sur ${limite_mo} Mo (${taux}%) | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${mo} Mo sur ${limite_mo} Mo (${taux}%) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${mo} Mo sur ${limite_mo} Mo (${taux}%) | ${perfdata}"
        exit $OK
        ;;

    evictions)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=10
        evictions=$(valeur evictions)
        [[ -z "$evictions" ]] && { echo "UNKNOWN - ${libelle} : compteur d'évictions non publié"; exit $UNKNOWN; }

        # Le compteur est cumulatif : seule sa variation a du sens
        mkdir -p "$REPERTOIRE_CACHE" 2>/dev/null
        empreinte=$(echo "${hote}_${port}" | tr -c 'a-zA-Z0-9' '_')
        fichier_cache="${REPERTOIRE_CACHE}/memcached_evictions_${empreinte}.dat"
        maintenant=$(date +%s)
        if [[ -r "$fichier_cache" ]]; then
            read -r date_precedente evictions_precedentes < "$fichier_cache"
        fi
        echo "${maintenant} ${evictions}" > "$fichier_cache" 2>/dev/null

        if [[ -z "${evictions_precedentes:-}" ]]; then
            echo "UNKNOWN - ${libelle} : première mesure, variation disponible au prochain passage"
            exit $UNKNOWN
        fi
        ecart_temps=$((maintenant - date_precedente))
        [[ "$ecart_temps" -le 0 ]] && { echo "UNKNOWN - ${libelle} : intervalle nul entre deux mesures"; exit $UNKNOWN; }
        if [[ "$evictions" -lt "$evictions_precedentes" ]]; then
            echo "UNKNOWN - ${libelle} : compteur réinitialisé (redémarrage du service)"
            exit $UNKNOWN
        fi
        par_seconde=$(awk -v a="$evictions" -v b="$evictions_precedentes" -v t="$ecart_temps" 'BEGIN{ printf "%.2f", (a-b)/t }')
        perfdata="'evictions_par_seconde'=${par_seconde};${seuil_warning};${seuil_critical};0 'evictions_total'=${evictions};;;0"

        if awk -v v="$par_seconde" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${par_seconde} éviction(s)/s, le cache est trop petit | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$par_seconde" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${par_seconde} éviction(s)/s | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${par_seconde} éviction(s)/s | ${perfdata}"
        exit $OK
        ;;

    connexions)
        [[ -z "$seuil_warning"  ]] && seuil_warning=800
        [[ -z "$seuil_critical" ]] && seuil_critical=1000
        connexions=$(valeur curr_connections)
        maximum=$(valeur max_connections)
        [[ -z "$connexions" ]] && { echo "UNKNOWN - ${libelle} : connexions non publiées"; exit $UNKNOWN; }
        perfdata="'connexions'=${connexions};${seuil_warning};${seuil_critical};0${maximum:+;0;${maximum}}"

        if [[ "$connexions" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${connexions} connexion(s) établie(s) | ${perfdata}"; exit $CRITICAL
        elif [[ "$connexions" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${connexions} connexion(s) établie(s) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${connexions} connexion(s) établie(s) | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (hit_ratio, memoire, evictions, connexions)"
        exit $UNKNOWN
        ;;
esac
