#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_spf_dkim_dmarc.sh
# Description : Contrôle les enregistrements d'authentification du courrier d'un
#               domaine : présence et politique de SPF, DKIM et DMARC. Une
#               politique absente ou permissive laisse usurper le domaine
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_spf_dkim_dmarc.sh -d <domaine> [-m <complet|spf|dkim|dmarc>]
#               [-s <selecteur>] [-p <politique_mini>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

domaine=""
mode="complet"
selecteur="default"
politique_mini="quarantine"
libelle=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -d <domaine> [options]

  -d  Domaine à contrôler (obligatoire)
  -m  Mode : complet (défaut), spf, dkim, dmarc
  -s  Sélecteur DKIM à tester (défaut default)
  -p  Politique DMARC minimale acceptée : none, quarantine (défaut), reject
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

while getopts "d:m:s:p:l:t:h" opt; do
    case $opt in
        d) domaine="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        s) selecteur="$OPTARG" ;;
        p) politique_mini="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$domaine" ]] && { echo "UNKNOWN - Domaine manquant (-d)"; exit $UNKNOWN; }
command -v dig >/dev/null 2>&1 || { echo "UNKNOWN - dig introuvable (paquet dnsutils)"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Authentification courrier ${domaine}"

interroger_txt() {
    timeout "$delai" dig +short +time=3 +tries=2 TXT "$1" 2>/dev/null | sed 's/" "//g' | tr -d '"'
}

# Un serveur DNS muet ne doit pas passer pour un enregistrement absent
statut_dns=$(timeout "$delai" dig +noall +comments +time=3 +tries=2 SOA "$domaine" 2>/dev/null | grep -oE 'status: [A-Z]+' | cut -d' ' -f2)
case "$statut_dns" in
    NOERROR)  ;;
    NXDOMAIN) echo "CRITICAL - ${libelle} : le domaine ${domaine} n'existe pas dans le DNS"; exit $CRITICAL ;;
    *)        echo "UNKNOWN - ${libelle} : résolution DNS en échec (${statut_dns:-aucune réponse})"; exit $UNKNOWN ;;
esac

problemes=""
avertissements=""
constats=""

if [[ "$mode" == "spf" || "$mode" == "complet" ]]; then
    spf=$(interroger_txt "$domaine" | grep -m1 '^v=spf1')
    if [[ -z "$spf" ]]; then
        problemes+="SPF absent / "
    else
        # ~all laisse passer en marquant, -all rejette : seul -all protège vraiment
        if echo "$spf" | grep -q '\-all'; then
            constats+="SPF strict / "
        elif echo "$spf" | grep -q '~all'; then
            avertissements+="SPF en mode souple (~all) / "
        elif echo "$spf" | grep -qE '\?all|\+all'; then
            problemes+="SPF permissif ($(echo "$spf" | grep -oE '[?+]all')) / "
        elif echo "$spf" | grep -q 'redirect='; then
            # Un redirect délègue l'évaluation à un autre domaine : pas de « all » attendu ici
            constats+="SPF délégué ($(echo "$spf" | grep -oE 'redirect=[^ ]+')) / "
        else
            avertissements+="SPF sans mécanisme final / "
        fi
        # Plus de 10 recherches DNS invalide l'évaluation SPF chez le destinataire
        recherches=$(echo "$spf" | grep -oE 'include:|a:|mx:|ptr:|exists:' | wc -l)
        [[ "$recherches" -gt 10 ]] && problemes+="SPF dépasse 10 recherches DNS (${recherches}) / "
    fi
fi

if [[ "$mode" == "dkim" || "$mode" == "complet" ]]; then
    dkim=$(interroger_txt "${selecteur}._domainkey.${domaine}")
    if [[ -z "$dkim" ]]; then
        # Le sélecteur varie d'un émetteur à l'autre : son absence n'est pas une preuve
        avertissements+="DKIM introuvable pour le sélecteur ${selecteur} / "
    elif echo "$dkim" | grep -q 'p='; then
        cle=$(echo "$dkim" | grep -oE 'p=[A-Za-z0-9+/=]+' | cut -d= -f2-)
        if [[ -z "$cle" ]]; then
            problemes+="DKIM révoqué (clé vide) / "
        else
            constats+="DKIM présent (${selecteur}) / "
        fi
    fi
fi

if [[ "$mode" == "dmarc" || "$mode" == "complet" ]]; then
    dmarc=$(interroger_txt "_dmarc.${domaine}" | grep -m1 '^v=DMARC1')
    if [[ -z "$dmarc" ]]; then
        problemes+="DMARC absent / "
    else
        politique=$(echo "$dmarc" | grep -oE 'p=[a-z]+' | head -1 | cut -d= -f2)
        case "${politique_mini}" in
            reject)     rang_mini=3 ;;
            quarantine) rang_mini=2 ;;
            *)          rang_mini=1 ;;
        esac
        case "${politique}" in
            reject)     rang=3 ;;
            quarantine) rang=2 ;;
            none)       rang=1 ;;
            *)          rang=0 ;;
        esac
        if [[ "$rang" -eq 0 ]]; then
            problemes+="DMARC sans politique lisible / "
        elif [[ "$rang" -lt "$rang_mini" ]]; then
            avertissements+="DMARC en p=${politique}, ${politique_mini} attendu / "
        else
            constats+="DMARC p=${politique} / "
        fi
        # Sans rua, aucun rapport n'est reçu : ce n'est pas une faiblesse (en ajouter
        # inonderait la boîte de rapports XML quotidiens), simple information
        echo "$dmarc" | grep -q 'rua=' || constats+="sans rapport (rua) / "
    fi
fi

case "$mode" in
    complet|spf|dkim|dmarc) ;;
    *) echo "UNKNOWN - Mode inconnu : ${mode} (complet, spf, dkim, dmarc)"; exit $UNKNOWN ;;
esac

nb_problemes=$(echo "$problemes" | grep -o ' / ' | wc -l)
nb_avertissements=$(echo "$avertissements" | grep -o ' / ' | wc -l)
perfdata="'problemes'=${nb_problemes};1;1;0 'avertissements'=${nb_avertissements};;;0"

if [[ -n "$problemes" ]]; then
    echo "CRITICAL - ${libelle} : ${problemes% / } | ${perfdata}"
    exit $CRITICAL
fi
if [[ -n "$avertissements" ]]; then
    echo "WARNING - ${libelle} : ${avertissements% / } | ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${constats% / } | ${perfdata}"
exit $OK
