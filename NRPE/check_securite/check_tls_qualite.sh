#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_tls_qualite.sh
# Description : Évalue la qualité d'une configuration TLS : protocoles obsolètes
#               encore acceptés, taille de clé, algorithme de signature et
#               complétude de la chaîne de certification
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_tls_qualite.sh -H <hote> [-P <port>] [-m <protocoles|cle|chaine|complet>]
#               [-S <nom_sni>] [-w <bits>] [-c <bits>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
port=443
mode="complet"
sni=""
seuil_warning=2048
seuil_critical=1024
libelle=""
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <hote> [options]

  -H  Hôte à tester (obligatoire)
  -P  Port (défaut 443)
  -m  Mode :
        complet    protocoles, clé et chaîne réunis (défaut)
        protocoles n'accepte plus SSLv3, TLS 1.0 ni TLS 1.1
        cle        taille de clé et algorithme de signature
        chaine     chaîne de certification complète et vérifiable
  -S  Nom SNI si différent de l'hôte
  -w  Taille de clé minimale acceptable (défaut 2048)
  -c  Taille de clé en dessous de laquelle c'est critique (défaut 1024)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

while getopts "H:P:m:S:w:c:l:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        P) port="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        S) sni="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$hote" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }
command -v openssl >/dev/null 2>&1 || { echo "UNKNOWN - openssl introuvable"; exit $UNKNOWN; }
[[ -z "$sni" ]] && sni="$hote"
[[ -z "$libelle" ]] && libelle="TLS ${hote}:${port}"

# Ouvre une session TLS et retourne la sortie d'openssl
negocier() {
    local protocole="$1"
    echo | timeout "$delai" openssl s_client -connect "${hote}:${port}" -servername "$sni" ${protocole} 2>&1
}

base=$(negocier "")
if echo "$base" | grep -qiE 'connect:errno|unable to connect|no route to host|Connection refused'; then
    echo "CRITICAL - ${libelle} : connexion impossible"
    exit $CRITICAL
fi
if ! echo "$base" | grep -q 'BEGIN CERTIFICATE'; then
    echo "CRITICAL - ${libelle} : aucune négociation TLS aboutie"
    exit $CRITICAL
fi

problemes=""
avertissements=""
score=0

if [[ "$mode" == "protocoles" || "$mode" == "complet" ]]; then
    for protocole in ssl3 tls1 tls1_1; do
        sortie=$(negocier "-${protocole}")
        # Un protocole obsolète accepté est une faille de configuration
        if echo "$sortie" | grep -q 'BEGIN CERTIFICATE'; then
            problemes+="${protocole} accepté / "
            score=$((score + 1))
        fi
    done
fi

if [[ "$mode" == "cle" || "$mode" == "complet" ]]; then
    bits=$(echo "$base" | grep -m1 -oE 'Server public key is [0-9]+ bit' | grep -oE '[0-9]+')
    certificat=$(echo "$base" | openssl x509 -noout -text 2>/dev/null)
    signature=$(echo "$certificat" | grep -m1 'Signature Algorithm' | sed 's/.*: //')
    type_cle=$(echo "$certificat" | grep -m1 -oE 'Public Key Algorithm: [a-zA-Z0-9_-]+' | sed 's/.*: //')

    # Une clé elliptique de 256 bits vaut une RSA de 3072 : appliquer le seuil RSA
    # à une courbe ferait crier au loup sur une configuration moderne
    if echo "$type_cle" | grep -qiE 'ecPublicKey|id-ecPublicKey|ED25519|ED448'; then
        seuil_warning_effectif=224
        seuil_critical_effectif=160
        famille="EC"
    else
        seuil_warning_effectif="$seuil_warning"
        seuil_critical_effectif="$seuil_critical"
        famille="RSA"
    fi

    if [[ -n "$bits" ]]; then
        if [[ "$bits" -le "$seuil_critical_effectif" ]]; then
            problemes+="clé ${famille} de ${bits} bits / "
            score=$((score + 2))
        elif [[ "$bits" -lt "$seuil_warning_effectif" ]]; then
            avertissements+="clé ${famille} de ${bits} bits / "
        fi
    fi
    if echo "$signature" | grep -qiE 'sha1|md5'; then
        problemes+="signature ${signature} / "
        score=$((score + 2))
    fi
fi

if [[ "$mode" == "chaine" || "$mode" == "complet" ]]; then
    verification=$(echo "$base" | grep -m1 'Verify return code' | sed 's/.*: //')
    if [[ -n "$verification" ]] && ! echo "$verification" | grep -q '^0 (ok)'; then
        # Une chaîne incomplète casse les clients qui n'ont pas l'intermédiaire en cache
        if echo "$verification" | grep -qiE 'self.signed|unable to get local issuer'; then
            avertissements+="chaîne : ${verification} / "
        else
            problemes+="chaîne : ${verification} / "
            score=$((score + 1))
        fi
    fi
fi

# openssl résume la session sur une ligne « New, TLSv1.3, Cipher is ... »
protocole_negocie=$(echo "$base" | grep -m1 -oE 'New, (TLSv[0-9.]+|SSLv[0-9]+)' | sed 's/New, //')
chiffrement=$(echo "$base" | grep -m1 -oE 'Cipher is [A-Za-z0-9_-]+' | sed 's/Cipher is //')
[[ -z "$protocole_negocie" ]] && protocole_negocie=$(echo "$base" | grep -m1 -oE 'Protocol *: *[A-Za-z0-9.]+' | sed 's/.*: *//')
[[ -z "$chiffrement" ]] && chiffrement=$(echo "$base" | grep -m1 -oE 'Cipher *: *[A-Za-z0-9_-]+' | sed 's/.*: *//')
perfdata="'problemes'=${score};1;2;0 'taille_cle'=${bits:-0}b;;;0"

if [[ -n "$problemes" ]]; then
    echo "CRITICAL - ${libelle} : ${problemes% / } (négocié ${protocole_negocie:-?} / ${chiffrement:-?}) | ${perfdata}"
    exit $CRITICAL
fi
if [[ -n "$avertissements" ]]; then
    echo "WARNING - ${libelle} : ${avertissements% / } (négocié ${protocole_negocie:-?} / ${chiffrement:-?}) | ${perfdata}"
    exit $WARNING
fi
detail_cle=""
[[ -n "${bits:-}" ]] && detail_cle=", clé ${famille} de ${bits} bits"
echo "OK - ${libelle} : ${protocole_negocie:-?} / ${chiffrement:-?}${detail_cle}, aucune faiblesse détectée | ${perfdata}"
exit $OK
