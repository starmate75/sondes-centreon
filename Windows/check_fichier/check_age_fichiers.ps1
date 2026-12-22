#Requires -Version 3.0
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# NOM         : check_age_fichiers.ps1
# DESCRIPTION : Détecte les fichiers stagnants sous une arborescence Windows
#               décrite par un masque à jokers multi-niveaux, et regroupe les
#               fichiers en défaut par les segments variables de ce masque
# USAGE       : check_age_fichiers.ps1 -Chemin <masque> [-Age <heures>]
#               [-Regroupement emplacement|fichier] [-MaxDetail <n>] [-MaxOctets <n>]
#               [-Cache <fichier>] [-Collecte] [-CacheMax <min>]
# AUTEUR      : Développé avec amour par Romain Joire
# VERSION     : 1.5
# DATE        : 2026-12-22
# =============================================================================
# Deux états seulement : OK tant qu'aucun fichier ne dépasse -Age, CRITICAL dès
# qu'un seul le dépasse. Pas de WARNING : un fichier non consommé est un défaut
# ou n'en est pas un, il n'y a pas de zone intermédiaire à arbitrer.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Fichiers d'échange Bizerba non consommés depuis plus d'une heure :
#   .\check_age_fichiers.ps1 -Chemin 'E:\bizerba\BizTrack\Comm\Biz_Echanges\Site_*\InputB\*\p0*.s00' -Age 1
#
#   Le masque accepte plusieurs niveaux de jokers : seules les branches
#   correspondantes sont ouvertes, contrairement à un parcours récursif complet.
#   Les segments joker du masque servent de clé de regroupement : ici la
#   contremarque (Site_*) et le numéro de balance, soit « Site_0453 / 007 ».
#
#   Mode collecte (tâche planifiée) puis lecture instantanée par la sonde :
#   .\check_age_fichiers.ps1 -Chemin '...' -Age 1 -Cache 'C:\ProgramData\centreon\bizerba.txt' -Collecte
#   .\check_age_fichiers.ps1 -Chemin '...' -Age 1 -Cache 'C:\ProgramData\centreon\bizerba.txt'
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_age_bizerba = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_age_fichiers.ps1" -Chemin "E:\bizerba\BizTrack\Comm\Biz_Echanges\Site_*\InputB\*\p0*.s00" -Age $ARG1$
#
#   --- Commande Centreon : trois formes selon le client et l'agent en face ---
#
#   Dans les trois, « -a 1 » est le SEUIL EN HEURES : cet argument arrive dans
#   -Age par le $ARG1$ de la declaration nsclient.ini. « -a 1 » alerte sur les
#   fichiers de plus d'une heure, « -a 5 » sur ceux de plus de cinq heures,
#   « -a 24 » sur ceux de plus d'un jour.
#
#   Client NRPE standard :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -t 60 -c check_age_bizerba -a 1
#
#   Client Centreon :
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 30 -c check_age_bizerba -a 1
#
#   Client Centreon face a un NSClient++ ancien (0.5.x) : « -2 » force le
#   protocole NRPE v2, le seul que cet agent connaisse — sans lui la reponse
#   est vide (« Receive header underflow, only 0 bytes received »). « -P »
#   doit valoir le « payload length » declare dans nsclient.ini, faute de quoi
#   le detail est tronque ; « -u » remonte un depassement de delai en UNKNOWN
#   plutot qu'en CRITICAL.
#   /usr/lib/nagios/plugins/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 30 -2 -u -P 8192 -c check_age_bizerba -a 1
# =============================================================================

param(
    [Parameter(Mandatory = $true)][string]$Chemin,
    [double]$Age      = 1,
    [ValidateSet('emplacement', 'fichier')][string]$Regroupement = 'emplacement',
    [int]$MaxDetail   = 0,
    [int]$MaxOctets   = 7000,
    [string]$Cache    = '',
    [switch]$Collecte,
    [int]$CacheMax    = 15
)

Set-StrictMode -Version 2.0

# Sur un Windows en locale francaise, {0:F2} produit « 6583,42 » : la virgule
# decimale casse le parsing de la perfdata cote broker
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

# Codes retour Nagios
$ETAT_OK       = 0
$ETAT_CRITICAL = 2
$ETAT_INCONNU  = 3

# Les lignes de sortie restent sans accent : elles traversent la console
# Windows puis NRPE, dont les pages de code ne concordent pas toujours.

# Rend un age en heures decimales sous forme lisible (45min, 3h12, 2j 03h)
function Format-Age {
    param([double]$Heures)

    if ($Heures -lt 1) { return ('{0}min' -f [int][Math]::Floor($Heures * 60)) }
    if ($Heures -lt 24) {
        $h = [int][Math]::Floor($Heures)
        return ('{0}h{1:D2}' -f $h, [int][Math]::Floor(($Heures - $h) * 60))
    }
    $j = [int][Math]::Floor($Heures / 24)
    return ('{0}j {1:D2}h' -f $j, [int][Math]::Floor($Heures - ($j * 24)))
}

# Ecrit la sortie au format Nagios puis termine avec le code correspondant
function Write-Sortie {
    param([int]$Code, [string]$Ligne, [string]$Perfdata = '', [string[]]$Detail = @())

    $sortie = $Ligne
    if ($Perfdata -ne '') { $sortie = "$Ligne | $Perfdata" }
    Write-Output $sortie
    foreach ($d in $Detail) { Write-Output $d }
    exit $Code
}

# Limite le detail en lignes (-MaxDetail) et en volume (-MaxOctets). Le
# transport NRPE plafonne la reponse : sans garde-fou, le protocole tronque au
# milieu d'une ligne. 0 desactive la limite correspondante.
function Limit-Detail {
    param([string[]]$Lignes)

    $garde = $Lignes.Count
    if ($MaxDetail -gt 0 -and $garde -gt $MaxDetail) { $garde = $MaxDetail }

    if ($MaxOctets -gt 0) {
        $octets = 0
        for ($i = 0; $i -lt $garde; $i++) {
            $octets += $Lignes[$i].Length + 1
            if ($octets -gt $MaxOctets) { $garde = $i; break }
        }
    }

    if ($garde -ge $Lignes.Count) { return $Lignes }

    $reste = $Lignes.Count - $garde
    if ($garde -eq 0) { return @("... $reste ligne(s) de detail, sortie trop volumineuse pour le transport") }
    return @($Lignes[0..($garde - 1)]) + @("... et $reste autre(s), sortie tronquee")
}

# Parcourt l'arborescence et regroupe les fichiers en defaut par segment joker
function Invoke-Scan {
    $debut     = Get-Date
    $total     = 0
    $nbVieux   = 0
    $ageMax    = 0.0
    $cleVieux  = ''
    $nomVieux  = ''
    $groupes   = @{}
    $fautifs   = New-Object System.Collections.ArrayList

    $joker = $Chemin.IndexOfAny([char[]]('*', '?'))
    if ($joker -ge 0) { $racine = $Chemin.Substring(0, $joker) } else { $racine = $Chemin }
    $racine = (Split-Path -Path $racine -Parent).TrimEnd('\')

    if (-not (Test-Path -LiteralPath $racine)) {
        Write-Sortie -Code $ETAT_INCONNU -Ligne "UNKNOWN - Chemin racine introuvable : $racine"
    }

    # Position des segments variables du masque, nom de fichier exclu : ce sont
    # eux qui identifient l'emplacement en defaut (contremarque, balance, ...)
    $segMasque = $Chemin.Substring($racine.Length + 1) -split '\\'
    $indices   = @()
    for ($i = 0; $i -lt $segMasque.Count - 1; $i++) {
        if ($segMasque[$i].IndexOfAny([char[]]('*', '?')) -ge 0) { $indices += $i }
    }

    Get-ChildItem -Path $Chemin -File -ErrorAction SilentlyContinue -ErrorVariable refus |
        ForEach-Object {
            $total++
            $ageFichier = ($debut - $_.LastWriteTime).TotalHours
            if ($ageFichier -gt $ageMax) { $ageMax = $ageFichier }
            if ($ageFichier -lt $Age) { return }

            $nbVieux++

            $relatif = $_.FullName.Substring($racine.Length + 1)
            if ($indices.Count -gt 0) {
                $segments = $relatif -split '\\'
                $cle = ($indices | ForEach-Object { $segments[$_] }) -join ' / '
            } else {
                $cle = Split-Path -Path $relatif -Parent
                if ($cle -eq '') { $cle = '.' }
            }

            if ($ageFichier -ge $ageMax) { $cleVieux = $cle; $nomVieux = $_.Name }

            if ($Regroupement -eq 'fichier') {
                [void]$fautifs.Add(@{ Cle = $cle; Nom = $_.Name; Age = $ageFichier })
                return
            }

            if (-not $groupes.ContainsKey($cle)) {
                $groupes[$cle] = @{ Nb = 0; AgeMax = 0.0; Fichier = '' }
            }
            $g = $groupes[$cle]
            $g.Nb++
            if ($ageFichier -gt $g.AgeMax) { $g.AgeMax = $ageFichier; $g.Fichier = $_.Name }
        }

    # Detail trie du plus ancien au plus recent : en cas de troncature, ce sont
    # les emplacements les plus en retard qui restent visibles
    if ($Regroupement -eq 'fichier') {
        $detail = @($fautifs | Sort-Object { $_.Age } -Descending | ForEach-Object {
            '{0} / {1} ({2})' -f $_.Cle, $_.Nom, (Format-Age $_.Age)
        })
        $nbEmplacements = @($fautifs | Group-Object { $_.Cle }).Count
    } else {
        $detail = @($groupes.GetEnumerator() | Sort-Object { $_.Value.AgeMax } -Descending | ForEach-Object {
            '{0} : {1} fichier(s), plus ancien {2} ({3})' -f `
                $_.Key, $_.Value.Nb, (Format-Age $_.Value.AgeMax), $_.Value.Fichier
        })
        $nbEmplacements = $groupes.Count
    }

    $detail = @(Limit-Detail -Lignes $detail)

    # Un masque sans correspondance n'est pas une erreur ; un dossier refuse ou
    # une coupure du partage, si : son contenu n'a pas ete controle
    $illisibles = @($refus | Where-Object { $_.CategoryInfo.Category -ne 'ObjectNotFound' })
    if ($illisibles.Count -gt 0) {
        $detail = @("Dossier illisible : $($illisibles[0].Exception.Message)") + $detail
    }

    return @{
        Total          = $total
        NbVieux        = $nbVieux
        AgeMax         = $ageMax
        PlusVieux      = $(if ($cleVieux -ne '') { "$cleVieux / $nomVieux" } else { '' })
        NbEmplacements = $nbEmplacements
        Detail         = $detail
        Illisibles     = $illisibles.Count
        Duree          = ((Get-Date) - $debut).TotalSeconds
    }
}

# Compose la ligne Nagios, la perfdata et le code retour a partir du bilan
function Build-Resultat {
    param($Bilan)

    $perfdata = ("'fichiers_vieux'={0};;0;0; 'fichier_plus_vieux_h'={1:F2};;{2};0; " +
                 "'emplacements_en_defaut'={3};;;0; 'fichiers_total'={4};;;0; 'duree_scan_s'={5:F2};;;0;") -f `
                 $Bilan.NbVieux, $Bilan.AgeMax, $Age, $Bilan.NbEmplacements, $Bilan.Total, $Bilan.Duree

    if ($Bilan.NbVieux -gt 0) {
        $ligne = "CRITICAL - {0} fichier(s) de plus de {1}h sur {2} emplacement(s) - plus ancien: {3} ({4}) - {5} fichier(s) presents" -f `
                 $Bilan.NbVieux, $Age, $Bilan.NbEmplacements, $Bilan.PlusVieux, (Format-Age $Bilan.AgeMax), $Bilan.Total
        return @{ Code = $ETAT_CRITICAL; Ligne = $ligne; Perfdata = $perfdata }
    }

    if ($Bilan.Illisibles -gt 0) {
        $ligne = "UNKNOWN - {0} dossier(s) illisible(s) par {1}, controle incomplet - {2} fichier(s) presents" -f `
                 $Bilan.Illisibles, [Environment]::UserName, $Bilan.Total
        return @{ Code = $ETAT_INCONNU; Ligne = $ligne; Perfdata = $perfdata }
    }

    $ligne = "OK - Aucun fichier de plus de {0}h - {1} fichier(s) presents, plus ancien {2}, scan {3:F1}s" -f `
             $Age, $Bilan.Total, (Format-Age $Bilan.AgeMax), $Bilan.Duree
    return @{ Code = $ETAT_OK; Ligne = $ligne; Perfdata = $perfdata }
}

# --- Mode collecte : scan complet, resultat depose dans le fichier de cache ---
if ($Collecte) {
    if ($Cache -eq '') {
        Write-Sortie -Code $ETAT_INCONNU -Ligne 'UNKNOWN - Mode -Collecte sans -Cache'
    }

    $bilan    = Invoke-Scan
    $resultat = Build-Resultat -Bilan $bilan
    $contenu  = New-Object System.Collections.ArrayList
    [void]$contenu.Add($resultat.Code)
    [void]$contenu.Add("$($resultat.Ligne) | $($resultat.Perfdata)")
    foreach ($d in $bilan.Detail) { [void]$contenu.Add($d) }

    $repCache = Split-Path -Path $Cache -Parent
    if (-not (Test-Path -LiteralPath $repCache)) { New-Item -ItemType Directory -Path $repCache -Force | Out-Null }
    Set-Content -LiteralPath $Cache -Value $contenu -Encoding ASCII

    Write-Output "OK - Collecte effectuee : $Cache"
    exit $ETAT_OK
}

# --- Mode lecture de cache : la sonde ne fait que relire le dernier scan ---
if ($Cache -ne '') {
    if (-not (Test-Path -LiteralPath $Cache)) {
        Write-Sortie -Code $ETAT_INCONNU -Ligne "UNKNOWN - Cache absent : $Cache"
    }

    $ageCache = ((Get-Date) - (Get-Item -LiteralPath $Cache).LastWriteTime).TotalMinutes
    if ($ageCache -gt $CacheMax) {
        Write-Sortie -Code $ETAT_INCONNU -Ligne ("UNKNOWN - Cache perime : {0:F0}min (max {1}min) - la tache planifiee ne tourne plus" -f $ageCache, $CacheMax)
    }

    $lignes = @(Get-Content -LiteralPath $Cache)
    if ($lignes.Count -lt 2) {
        Write-Sortie -Code $ETAT_INCONNU -Ligne "UNKNOWN - Cache illisible : $Cache"
    }

    foreach ($l in $lignes[1..($lignes.Count - 1)]) { Write-Output $l }
    exit ([int]$lignes[0])
}

# --- Mode direct ---
$bilan    = Invoke-Scan
$resultat = Build-Resultat -Bilan $bilan
Write-Sortie -Code $resultat.Code -Ligne $resultat.Ligne -Perfdata $resultat.Perfdata -Detail $bilan.Detail
