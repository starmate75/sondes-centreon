#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_baie_snmp.sh
# Description : Supervise en SNMP une baie de stockage ou un serveur au travers
#               des MIB standard : état des composants physiques, ventilateurs,
#               alimentations et capteurs, sans dépendre du constructeur
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_baie_snmp.sh -H <hote> -m <composants|alimentations|ventilateurs|temperature|constructeur>
#               [-C <communaute>] [-v <version>] [-o <oid>] [-e <etats_ok>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# MIB ENTITY-SENSOR et ENTITY-MIB, communes à la plupart des constructeurs
readonly OID_NOM_ENTITE="1.3.6.1.2.1.47.1.1.1.1.7"
readonly OID_CLASSE_ENTITE="1.3.6.1.2.1.47.1.1.1.1.5"
readonly OID_VALEUR_CAPTEUR="1.3.6.1.2.1.99.1.1.1.4"
readonly OID_TYPE_CAPTEUR="1.3.6.1.2.1.99.1.1.1.1"
readonly OID_ECHELLE_CAPTEUR="1.3.6.1.2.1.99.1.1.1.2"
readonly OID_PRECISION_CAPTEUR="1.3.6.1.2.1.99.1.1.1.3"
readonly OID_ETAT_CAPTEUR="1.3.6.1.2.1.99.1.1.1.5"

hote=""
mode=""
communaute="public"
version="2c"
oid_personnalise=""
etats_ok="1"
seuil_warning=""
seuil_critical=""
libelle=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <hote> -m <mode> [options]

  -H  Hôte à interroger (obligatoire)
  -m  Mode (obligatoire) :
        composants    capteurs en état anormal (ENTITY-SENSOR-MIB)
        alimentations entités de classe alimentation présentes
        ventilateurs  entités de classe ventilateur présentes
        temperature   température maximale relevée par les capteurs
        constructeur  état lu sur un OID propre au constructeur (-o obligatoire)
  -C  Communauté SNMP (défaut public)
  -v  Version SNMP (défaut 2c)
  -o  OID d'état à interroger en mode constructeur
  -e  Valeurs considérées comme normales, séparées par des virgules (défaut 1)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

while getopts "H:m:C:v:o:e:w:c:l:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        C) communaute="$OPTARG" ;;
        v) version="$OPTARG" ;;
        o) oid_personnalise="$OPTARG" ;;
        e) etats_ok="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$hote" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }
[[ -z "$mode" ]] && { echo "UNKNOWN - Mode manquant (-m)"; exit $UNKNOWN; }
command -v snmpwalk >/dev/null 2>&1 || { echo "UNKNOWN - snmpwalk introuvable (paquet snmp)"; exit $UNKNOWN; }
command -v snmpget  >/dev/null 2>&1 || { echo "UNKNOWN - snmpget introuvable (paquet snmp)";  exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Baie SNMP"

# Récupère une sous-arborescence SNMP sous la forme « index<TAB>valeur »
lire() {
    local racine="$1"
    snmpwalk -v "$version" -c "$communaute" -t "$delai" -r 1 -Oqn "$hote" "$racine" 2>/dev/null \
        | sed -E "s|^\.?${racine//./\\.}\.||; s/\"//g; s/ /\t/"
}

# Sans ce contrôle, un équipement injoignable et un équipement sans la MIB
# donneraient le même UNKNOWN, alors que le premier est une panne
snmpget -v "$version" -c "$communaute" -t "$delai" -r 1 -Oqv "$hote" 1.3.6.1.2.1.1.3.0 >/dev/null 2>&1 || {
    echo "CRITICAL - ${libelle} : ${hote} ne répond pas en SNMP"
    exit $CRITICAL
}

case "$mode" in
    composants)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        etats=$(lire "$OID_ETAT_CAPTEUR")
        if [[ -z "$etats" ]] || echo "$etats" | grep -qE 'No Such|No more'; then
            echo "UNKNOWN - ${libelle} : ENTITY-SENSOR-MIB non exposée par ${hote}"
            exit $UNKNOWN
        fi
        noms=$(lire "$OID_NOM_ENTITE")

        # ENTITY-SENSOR : 1=ok, 2=unavailable, 3=nonoperational
        resultat=$(awk -F'\t' '
            NR==FNR { nom[$1]=$2; next }
            { total++
              if ($2 != 1) { anormaux++; liste = liste (($1 in nom) ? nom[$1] : $1) "(" $2 ") " } }
            END { printf "%d|%d|%s", total+0, anormaux+0, liste }
        ' <(echo "$noms") <(echo "$etats"))
        IFS='|' read -r total anormaux liste <<< "$resultat"

        perfdata="'capteurs_anormaux'=${anormaux};${seuil_warning};${seuil_critical};0 'capteurs'=${total};;;0"
        if [[ "$anormaux" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${anormaux}/${total} capteur(s) anormaux : $(echo "$liste" | cut -c1-150)| ${perfdata}"
            exit $CRITICAL
        elif [[ "$anormaux" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${anormaux}/${total} capteur(s) anormaux : $(echo "$liste" | cut -c1-150)| ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} capteur(s), tous en état normal | ${perfdata}"
        exit $OK
        ;;

    alimentations|ventilateurs)
        # ENTITY-MIB, classe physique : 6 = alimentation, 7 = ventilateur
        classe_cible=6
        sujet="alimentation(s)"
        [[ "$mode" == "ventilateurs" ]] && { classe_cible=7; sujet="ventilateur(s)"; }

        classes=$(lire "$OID_CLASSE_ENTITE")
        if [[ -z "$classes" ]] || echo "$classes" | grep -qE 'No Such|No more'; then
            echo "UNKNOWN - ${libelle} : ENTITY-MIB non exposée par ${hote}"
            exit $UNKNOWN
        fi
        noms=$(lire "$OID_NOM_ENTITE")

        resultat=$(awk -F'\t' -v cible="$classe_cible" '
            NR==FNR { nom[$1]=$2; next }
            $2 == cible { total++; liste = liste (($1 in nom) ? nom[$1] : $1) " " }
            END { printf "%d|%s", total+0, liste }
        ' <(echo "$noms") <(echo "$classes"))
        IFS='|' read -r total liste <<< "$resultat"

        perfdata="'elements'=${total};${seuil_warning};${seuil_critical};0"
        if [[ "${total:-0}" -eq 0 ]]; then
            echo "UNKNOWN - ${libelle} : aucune ${sujet} déclarée dans l'ENTITY-MIB | ${perfdata}"
            exit $UNKNOWN
        fi
        # Un élément manquant par rapport à l'attendu signale un module retiré ou mort
        if [[ -n "$seuil_critical" ]] && [[ "$total" -le "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${total} ${sujet} détectée(s) : $(echo "$liste" | cut -c1-150)| ${perfdata}"
            exit $CRITICAL
        elif [[ -n "$seuil_warning" ]] && [[ "$total" -le "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${total} ${sujet} détectée(s) : $(echo "$liste" | cut -c1-150)| ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} ${sujet} détectée(s) | ${perfdata}"
        exit $OK
        ;;

    temperature)
        [[ -z "$seuil_warning"  ]] && seuil_warning=40
        [[ -z "$seuil_critical" ]] && seuil_critical=50
        valeurs=$(lire "$OID_VALEUR_CAPTEUR")
        if [[ -z "$valeurs" ]] || echo "$valeurs" | grep -qE 'No Such|No more'; then
            echo "UNKNOWN - ${libelle} : capteurs ENTITY-SENSOR non exposés par ${hote}"
            exit $UNKNOWN
        fi
        noms=$(lire "$OID_NOM_ENTITE")

        # Type 8 = degrés Celsius. Valeur réelle = brute × 10^(3 × (échelle - 9)) / 10^précision ;
        # un capteur dont l'état n'est pas « ok » (1) ne donne pas de mesure exploitable
        resultat=$(LC_ALL=C awk -F'\t' '
            FILENAME != fichier { fichier = FILENAME; rang++ }
            rang == 1 { nom[$1] = $2; next }
            rang == 2 { type[$1] = $2 + 0; next }
            rang == 3 { echelle[$1] = $2 + 0; next }
            rang == 4 { precision[$1] = $2 + 0; next }
            rang == 5 { etat[$1] = $2 + 0; next }
            {
                if (type[$1] != 8 || $2 !~ /^-?[0-9]+$/) next
                if (($1 in etat) && etat[$1] != 1) next
                valeur = $2 / 10 ^ precision[$1]
                if (echelle[$1] > 0) valeur *= 10 ^ (3 * (echelle[$1] - 9))
                n++
                if (n == 1 || valeur > max) { max = valeur; nom_max = ($1 in nom) ? nom[$1] : $1 }
            }
            END { printf "%d|%.1f|%s", n, max, nom_max }
        ' <(echo "$noms") <(lire "$OID_TYPE_CAPTEUR" | sed -E 's/\t[^0-9]*([0-9]+).*/\t\1/') \
          <(lire "$OID_ECHELLE_CAPTEUR" | sed -E 's/\t[^0-9]*([0-9]+).*/\t\1/') <(lire "$OID_PRECISION_CAPTEUR") \
          <(lire "$OID_ETAT_CAPTEUR" | sed -E 's/\t[^0-9]*([0-9]+).*/\t\1/') <(echo "$valeurs"))
        IFS='|' read -r nombre maximum nom_max <<< "$resultat"

        [[ "${nombre:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun capteur de température identifié"; exit $UNKNOWN; }
        perfdata="'temperature'=${maximum};${seuil_warning};${seuil_critical};0 'capteurs'=${nombre};;;0"

        if LC_ALL=C awk -v v="$maximum" -v s="$seuil_critical" 'BEGIN { exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${maximum}°C sur ${nom_max} | ${perfdata}"; exit $CRITICAL
        elif LC_ALL=C awk -v v="$maximum" -v s="$seuil_warning" 'BEGIN { exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${maximum}°C sur ${nom_max} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${maximum}°C au plus chaud (${nom_max}), ${nombre} capteur(s) | ${perfdata}"
        exit $OK
        ;;

    constructeur)
        [[ -z "$oid_personnalise" ]] && { echo "UNKNOWN - OID constructeur manquant (-o)"; exit $UNKNOWN; }
        valeurs=$(lire "$oid_personnalise")
        if [[ -z "$valeurs" ]] || echo "$valeurs" | grep -qE 'No Such|No more'; then
            echo "UNKNOWN - ${libelle} : OID ${oid_personnalise} inconnu de ${hote}"
            exit $UNKNOWN
        fi

        resultat=$(awk -F'\t' -v ok="$etats_ok" '
            BEGIN { n = split(ok, tableau, ","); for (i = 1; i <= n; i++) normal[tableau[i]] = 1 }
            { total++
              valeur = $2
              gsub(/^ +| +$/, "", valeur)
              if (!(valeur in normal)) { anormaux++; liste = liste $1 "=" valeur " " } }
            END { printf "%d|%d|%s", total+0, anormaux+0, liste }
        ' <<< "$valeurs")
        IFS='|' read -r total anormaux liste <<< "$resultat"

        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        perfdata="'elements_anormaux'=${anormaux};${seuil_warning};${seuil_critical};0 'elements'=${total};;;0"

        if [[ "$anormaux" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${anormaux}/${total} élément(s) hors état normal : $(echo "$liste" | cut -c1-150)| ${perfdata}"
            exit $CRITICAL
        elif [[ "$anormaux" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${anormaux}/${total} élément(s) hors état normal : $(echo "$liste" | cut -c1-150)| ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} élément(s), tous en état normal | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (composants, alimentations, ventilateurs, temperature, constructeur)"
        exit $UNKNOWN
        ;;
esac
