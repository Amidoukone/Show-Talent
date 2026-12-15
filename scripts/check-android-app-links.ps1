<#
.SYNOPSIS
    Verifie qu'un APK peut reellement ouvrir les liens adfoot.org.

.DESCRIPTION
    Android n'ouvre une application sur un lien https que si le couple
    (package, empreinte SHA-256 du certificat de signature) est declare dans
    le fichier assetlinks.json servi par le domaine. Rien dans la chaine de
    build ne verifie cela : un APK dont la signature n'est pas declaree
    s'installe, se lance et fonctionne parfaitement -- seuls les liens
    partent silencieusement dans le navigateur.

    C'est exactement ce qui s'est passe le 2026-12-15 avec
    adfoot-production-1.2.0-69-profile. Une build `profile` est signee avec
    le certificat de debug d'Android (CN=Android Debug), jamais declare en
    production, donc jamais verifiable. Le symptome -- "le lien ouvre le
    navigateur alors que l'application est installee" -- ne disait rien de
    sa cause, et la seule facon de trancher etait de lire le certificat de
    l'artefact et de le comparer au fichier en ligne. Ce script fait les
    deux, en quelques secondes, avant l'installation.

    Il verifie aussi le fichier Apple (apple-app-site-association) du meme
    domaine, qui gouverne la meme fonction cote iOS.

.PARAMETER ApkPath
    APK a verifier. Par defaut, le plus recent de artifacts\android.

.PARAMETER Flavor
    Flavor dont on lit l'hote de liens dans android\app\build.gradle :
    production, staging ou local. Deduit du nom de fichier si absent.

.EXAMPLE
    .\scripts\check-android-app-links.ps1
    .\scripts\check-android-app-links.ps1 -ApkPath build\app\outputs\flutter-apk\app-production-release.apk
#>

[CmdletBinding()]
param(
    [string]$ApkPath,
    [ValidateSet('production', 'staging', 'local')]
    [string]$Flavor
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot

function Write-Check {
    param([string]$Label, [string]$Value)
    Write-Host ("  {0,-22} {1}" -f $Label, $Value)
}

function Fail {
    param([string]$Message, [string[]]$Hints = @())
    Write-Host ''
    Write-Host "ECHEC : $Message" -ForegroundColor Red
    foreach ($hint in $Hints) { Write-Host "  - $hint" -ForegroundColor Yellow }
    exit 1
}

# --- 1. L'APK -------------------------------------------------------------

if (-not $ApkPath) {
    $artifactDir = Join-Path $repoRoot 'artifacts\android'
    $candidate = $null
    if (Test-Path $artifactDir) {
        $candidate = Get-ChildItem -Path $artifactDir -Filter '*.apk' |
            Sort-Object LastWriteTime -Descending |
            Select-Object -First 1
    }
    if (-not $candidate) {
        Fail 'Aucun APK a verifier.' @(
            'Passez -ApkPath <chemin>, ou construisez un APK release d abord.'
        )
    }
    $ApkPath = $candidate.FullName
}

if (-not (Test-Path $ApkPath)) {
    Fail "APK introuvable : $ApkPath"
}
$ApkPath = (Resolve-Path $ApkPath).Path
$apkName = Split-Path -Leaf $ApkPath

if (-not $Flavor) {
    switch -Regex ($apkName) {
        'staging' { $Flavor = 'staging'; break }
        'local' { $Flavor = 'local'; break }
        default { $Flavor = 'production' }
    }
}

Write-Host ''
Write-Host 'Verification des liens d application Android' -ForegroundColor Cyan
Write-Check 'APK' $apkName
Write-Check 'Flavor' $Flavor

# Une build profile ou debug ne peut pas etre signee par la cle de release.
# Le dire avant d aller plus loin evite de faire lire au lecteur une
# comparaison d empreintes dont la conclusion est deja ecrite dans le nom.
if ($apkName -match 'profile|debug') {
    Write-Host ''
    Write-Host 'Attention : cet artefact est une build profile/debug.' -ForegroundColor Yellow
    Write-Host '  Elle est signee avec le certificat de debug d Android, qui n est' -ForegroundColor Yellow
    Write-Host '  pas declare dans assetlinks.json. Les liens partiront dans le' -ForegroundColor Yellow
    Write-Host '  navigateur, quoi que dise la suite. Testez les liens avec un APK' -ForegroundColor Yellow
    Write-Host '  release signe.' -ForegroundColor Yellow
}

# --- 2. L hote declare dans le build ---------------------------------------

$gradlePath = Join-Path $repoRoot 'android\app\build.gradle'
$gradle = Get-Content -Raw -Encoding UTF8 $gradlePath
$flavorBlock = [regex]::Match(
    $gradle,
    "(?s)\b$Flavor\s*\{(.*?)\n\s{8}\}"
)
if (-not $flavorBlock.Success) {
    Fail "Flavor '$Flavor' introuvable dans android\app\build.gradle."
}
$hostMatch = [regex]::Match(
    $flavorBlock.Groups[1].Value,
    'adfootLinkHost\s*=\s*"([^"]+)"'
)
$schemeMatch = [regex]::Match(
    $flavorBlock.Groups[1].Value,
    'adfootLinkScheme\s*=\s*"([^"]+)"'
)
if (-not $hostMatch.Success) {
    Fail "adfootLinkHost absent du flavor '$Flavor'."
}
$linkHost = $hostMatch.Groups[1].Value
Write-Check 'Hote des liens' $linkHost
if ($schemeMatch.Success) {
    Write-Check 'Schema prive' ("{0}://v/<id>" -f $schemeMatch.Groups[1].Value)
} else {
    Fail "adfootLinkScheme absent du flavor '$Flavor'." @(
        'Le repli hors navigateur (WhatsApp, Facebook) depend de ce schema.'
    )
}

# --- 3. Le certificat et le package reels de l APK --------------------------

$apksigner = Get-ChildItem -Path "$env:LOCALAPPDATA\Android\Sdk\build-tools" -Directory -ErrorAction SilentlyContinue |
    Sort-Object Name -Descending |
    ForEach-Object { Join-Path $_.FullName 'apksigner.bat' } |
    Where-Object { Test-Path $_ } |
    Select-Object -First 1
if (-not $apksigner) {
    Fail 'apksigner introuvable dans le SDK Android.' @(
        'Installez les build-tools, ou lancez ce script sur une machine qui les a.'
    )
}

$certOutput = & $apksigner verify --print-certs $ApkPath 2>&1
if ($LASTEXITCODE -ne 0) {
    Fail "apksigner n a pas pu lire l APK.`n$certOutput"
}
$fingerprints = @()
foreach ($line in $certOutput) {
    $m = [regex]::Match([string]$line, 'SHA-256 digest:\s*([0-9a-fA-F]{64})')
    if ($m.Success) {
        $hex = $m.Groups[1].Value.ToUpperInvariant()
        $pairs = for ($i = 0; $i -lt $hex.Length; $i += 2) { $hex.Substring($i, 2) }
        $fingerprints += ($pairs -join ':')
    }
}
if ($fingerprints.Count -eq 0) {
    Fail 'Aucune empreinte SHA-256 trouvee dans la signature de l APK.'
}

$isDebugCert = ($certOutput | Where-Object { "$_" -match 'CN=Android Debug' }).Count -gt 0
$packageName = 'org.adfoot.app'
if ($Flavor -ne 'production') { $packageName = "org.adfoot.app.$Flavor" }

Write-Check 'Package attendu' $packageName
Write-Check 'Signature APK' $fingerprints[0]
if ($isDebugCert) {
    Write-Check '' '(certificat de debug Android)'
}

# --- 4. Ce que le domaine declare reellement --------------------------------

# L API de Google plutot que le fichier brut : c est le meme verificateur que
# celui d Android, donc un JSON mal forme ou un redirect y echoue comme sur
# un telephone, au lieu de passer une lecture locale indulgente.
$statementsUrl = 'https://digitalassetlinks.googleapis.com/v1/statements:list' +
    "?source.web.site=https://$linkHost" +
    '&relation=delegate_permission/common.handle_all_urls'
try {
    $statements = Invoke-RestMethod -Uri $statementsUrl -Method Get -TimeoutSec 20
} catch {
    Fail "Impossible d interroger Digital Asset Links pour $linkHost. $_"
}

$declared = @()
foreach ($statement in @($statements.statements)) {
    $androidApp = $statement.target.androidApp
    if (-not $androidApp) { continue }
    $declared += [pscustomobject]@{
        Package     = [string]$androidApp.packageName
        Fingerprint = ([string]$androidApp.certificate.sha256Fingerprint).ToUpperInvariant()
    }
}
if ($declared.Count -eq 0) {
    Fail "https://$linkHost ne declare aucune application Android." @(
        'Verifiez site_pub\.well-known\assetlinks.json puis redeployez le hosting.'
    )
}

Write-Host ''
Write-Host "  Declare par https://$linkHost :"
foreach ($entry in $declared) {
    Write-Host ("    {0,-26} {1}" -f $entry.Package, $entry.Fingerprint)
}

$matched = $declared | Where-Object {
    $_.Package -eq $packageName -and $fingerprints -contains $_.Fingerprint
}

# --- 5. Le fichier Apple du meme domaine ------------------------------------

$aasaOk = $false
$aasaError = ''
try {
    # Invoke-RestMethod, pas Invoke-WebRequest : sous Windows PowerShell 5.1
    # en mode non interactif, Invoke-WebRequest tente le moteur Internet
    # Explorer et echoue avec "n est pas en mode interactif" -- ce qui se
    # lisait ici comme un fichier Apple absent alors qu il etait correct.
    $aasaJson = Invoke-RestMethod -Uri "https://$linkHost/.well-known/apple-app-site-association" -TimeoutSec 20
    foreach ($detail in @($aasaJson.applinks.details)) {
        foreach ($path in @($detail.paths)) {
            if ($path -eq '/v/*') { $aasaOk = $true }
        }
        foreach ($component in @($detail.components)) {
            if ($component.'/' -eq '/v/*' -and -not $component.exclude) { $aasaOk = $true }
        }
    }
    if (-not $aasaOk) { $aasaError = '/v/* absent du fichier' }
} catch {
    $aasaError = $_.Exception.Message
}

Write-Host ''
if ($aasaOk) {
    Write-Host "  iOS : /v/* est bien declare dans apple-app-site-association." -ForegroundColor Green
} else {
    Write-Host "  iOS : /v/* non confirme ($aasaError)." -ForegroundColor Yellow
}

# --- 6. Verdict -------------------------------------------------------------

Write-Host ''
if (-not $matched) {
    $hints = @(
        "Le couple ($packageName, $($fingerprints[0])) n est pas declare.",
        'Un lien https ouvrira donc le navigateur, pas l application.'
    )
    if ($isDebugCert) {
        $hints += 'Cet APK est signe en debug : construisez un release signe pour tester les liens.'
        $hints += 'flutter build apk --release --flavor production'
    } else {
        $hints += "Ajoutez l empreinte a site_pub\.well-known\assetlinks.json, puis deployez le hosting."
    }
    Fail 'La signature de cet APK ne peut pas ouvrir les liens du domaine.' $hints
}

Write-Host 'OK : cet APK peut ouvrir les liens https de ce domaine.' -ForegroundColor Green
Write-Host ''
Write-Host 'Sur un telephone, l etat reel se lit avec :' -ForegroundColor DarkGray
Write-Host "  adb shell pm get-app-links $packageName" -ForegroundColor DarkGray
Write-Host '  (attendu : verified pour ' -NoNewline -ForegroundColor DarkGray
Write-Host "$linkHost)" -ForegroundColor DarkGray
exit 0
