param(
    [string]$AssetLinksPath = "site_pub/.well-known/assetlinks.json",
    [string]$ReleasePackageName = "org.adfoot.app",
    [string]$StagingPackageName = "org.adfoot.app.staging",
    [string]$ReleaseFingerprint,
    [string]$StagingFingerprint,
    [string]$KeystorePath,
    [string]$StorePassword,
    [string]$KeyAlias,
    [string]$KeyPassword,
    [switch]$PrintOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Read-KeyValueFile {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $result = @{}
    if (-not (Test-Path -LiteralPath $Path)) {
        return $result
    }

    foreach ($line in Get-Content -LiteralPath $Path) {
        $trimmed = $line.Trim()
        if (-not $trimmed -or $trimmed.StartsWith("#")) {
            continue
        }

        $parts = $trimmed.Split("=", 2)
        if ($parts.Count -ne 2) {
            continue
        }

        $result[$parts[0].Trim()] = $parts[1].Trim()
    }

    return $result
}

function Resolve-KeystoreInfoFromKeyProperties {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot
    )

    $androidDir = Join-Path $RepoRoot "android"
    $path = Join-Path $androidDir "key.properties"
    $props = Read-KeyValueFile -Path $path
    if ($props.Count -eq 0) {
        return $null
    }

    $rawStoreFile = if ($props.ContainsKey("storeFile")) { [string]$props["storeFile"] } else { "" }
    $resolvedStoreFile = if ([string]::IsNullOrWhiteSpace($rawStoreFile)) {
        $null
    } elseif ([System.IO.Path]::IsPathRooted($rawStoreFile)) {
        $rawStoreFile
    } else {
        Join-Path $androidDir $rawStoreFile
    }

    return @{
        keystorePath = $resolvedStoreFile
        storePassword = if ($props.ContainsKey("storePassword")) { [string]$props["storePassword"] } else { "" }
        keyAlias = if ($props.ContainsKey("keyAlias")) { [string]$props["keyAlias"] } else { "" }
        keyPassword = if ($props.ContainsKey("keyPassword")) { [string]$props["keyPassword"] } else { "" }
    }
}

function Get-Sha256Fingerprint {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ResolvedKeystorePath,
        [Parameter(Mandatory = $true)]
        [string]$Alias,
        [Parameter(Mandatory = $true)]
        [string]$ResolvedStorePassword,
        [string]$ResolvedKeyPassword
    )

    $candidateKeytool = if ($env:JAVA_HOME) {
        Join-Path $env:JAVA_HOME "bin/keytool.exe"
    } else {
        ""
    }
    $keytool = if ($candidateKeytool -and (Test-Path -LiteralPath $candidateKeytool)) {
        $candidateKeytool
    } else {
        "keytool"
    }

    if ([string]::IsNullOrWhiteSpace($ResolvedKeyPassword)) {
        $ResolvedKeyPassword = $ResolvedStorePassword
    }

    $args = @(
        # Pinned, not inherited: keytool 25 (Android Studio's JBR) dies while
        # printing any certificate under a French locale -- its resource
        # bundle holds a format specifier the code never fills. The pattern
        # below stays loose anyway, because an operator can still point
        # JAVA_HOME at a JDK this flag does not reach.
        "-J-Duser.language=en",
        "-J-Duser.country=US",
        "-list",
        "-v",
        "-keystore", $ResolvedKeystorePath,
        "-alias", $Alias,
        "-storepass", $ResolvedStorePassword,
        "-keypass", $ResolvedKeyPassword
    )

    $output = & $keytool @args 2>&1
    if ($LASTEXITCODE -gt 0) {
        throw "keytool failed to read keystore fingerprint (exit code $LASTEXITCODE)."
    }

    # keytool's own label is locale-dependent -- an English JDK prints
    # "SHA256:", a French one "SHA 256:" (observed directly on this machine).
    # Matching loosely on "SHA" + optional separators + "256" avoids silently
    # finding nothing just because the JRE's default locale changed.
    $fingerprintPattern = 'SHA[\s-]*256\s*:\s*([A-Fa-f0-9:]+)'
    $line = $output | Where-Object { $_ -match $fingerprintPattern } | Select-Object -First 1
    if ($null -eq $line) {
        throw "Unable to extract SHA256 fingerprint from keytool output."
    }

    $match = [regex]::Match([string]$line, $fingerprintPattern)
    if (-not $match.Success) {
        throw "Unable to parse SHA256 fingerprint."
    }

    return $match.Groups[1].Value.Trim()
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$resolvedAssetLinksPath = if ([System.IO.Path]::IsPathRooted($AssetLinksPath)) {
    $AssetLinksPath
} else {
    Join-Path $repoRoot $AssetLinksPath
}

if (-not (Test-Path -LiteralPath $resolvedAssetLinksPath)) {
    Write-Error "Missing assetlinks file: $resolvedAssetLinksPath"
    exit 1
}

$autoInfo = Resolve-KeystoreInfoFromKeyProperties -RepoRoot $repoRoot
if ([string]::IsNullOrWhiteSpace($KeystorePath) -and $null -ne $autoInfo) {
    $KeystorePath = [string]$autoInfo["keystorePath"]
}
if ([string]::IsNullOrWhiteSpace($StorePassword) -and $null -ne $autoInfo) {
    $StorePassword = [string]$autoInfo["storePassword"]
}
if ([string]::IsNullOrWhiteSpace($KeyAlias) -and $null -ne $autoInfo) {
    $KeyAlias = [string]$autoInfo["keyAlias"]
}
if ([string]::IsNullOrWhiteSpace($KeyPassword) -and $null -ne $autoInfo) {
    $KeyPassword = [string]$autoInfo["keyPassword"]
}

if ([string]::IsNullOrWhiteSpace($ReleaseFingerprint)) {
    if (
        -not [string]::IsNullOrWhiteSpace($KeystorePath) -and
        -not [string]::IsNullOrWhiteSpace($StorePassword) -and
        -not [string]::IsNullOrWhiteSpace($KeyAlias)
    ) {
        $resolvedKeystorePath = if ([System.IO.Path]::IsPathRooted($KeystorePath)) {
            $KeystorePath
        } else {
            Join-Path $repoRoot $KeystorePath
        }

        if (-not (Test-Path -LiteralPath $resolvedKeystorePath)) {
            Write-Error "Keystore not found: $resolvedKeystorePath"
            exit 1
        }

        $ReleaseFingerprint = Get-Sha256Fingerprint `
            -ResolvedKeystorePath $resolvedKeystorePath `
            -Alias $KeyAlias `
            -ResolvedStorePassword $StorePassword `
            -ResolvedKeyPassword $KeyPassword
    }
}

if ([string]::IsNullOrWhiteSpace($ReleaseFingerprint) -and [string]::IsNullOrWhiteSpace($StagingFingerprint)) {
    Write-Error "No fingerprint provided. Provide ReleaseFingerprint or keystore credentials."
    exit 1
}

$rawJson = Get-Content -LiteralPath $resolvedAssetLinksPath -Raw
$assetLinks = $rawJson | ConvertFrom-Json
$updated = $false

function Merge-Sha256Fingerprints {
    param(
        [Parameter(Mandatory = $false)]
        $Existing,
        [Parameter(Mandatory = $true)]
        [string]$Added
    )

    $merged = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($item in @($Existing)) {
        $text = [string]$item
        if ([string]::IsNullOrWhiteSpace($text) -or $text -match 'REPLACE_WITH_') {
            continue
        }
        $normalized = $text.Trim().ToUpperInvariant()
        if ($seen.Add($normalized)) {
            $merged.Add($normalized)
        }
    }

    $normalizedAdded = $Added.Trim().ToUpperInvariant()
    if (-not [string]::IsNullOrWhiteSpace($normalizedAdded) -and $seen.Add($normalizedAdded)) {
        $merged.Add($normalizedAdded)
    }

    return @($merged)
}

foreach ($entry in $assetLinks) {
    $pkg = [string]$entry.target.package_name
    if ($pkg -eq $ReleasePackageName -and -not [string]::IsNullOrWhiteSpace($ReleaseFingerprint)) {
        # Preserve existing non-placeholder fingerprints (e.g. Google Play App
        # Signing key) alongside the upload keystore fingerprint so App Links
        # keep verifying for Play Store installs.
        $entry.target.sha256_cert_fingerprints = Merge-Sha256Fingerprints `
            -Existing $entry.target.sha256_cert_fingerprints `
            -Added $ReleaseFingerprint
        $updated = $true
    }
    if ($pkg -eq $StagingPackageName -and -not [string]::IsNullOrWhiteSpace($StagingFingerprint)) {
        $entry.target.sha256_cert_fingerprints = Merge-Sha256Fingerprints `
            -Existing $entry.target.sha256_cert_fingerprints `
            -Added $StagingFingerprint
        $updated = $true
    }
}

if (-not $updated) {
    Write-Error "No matching package entry updated in assetlinks.json."
    exit 1
}

$jsonOut = $assetLinks | ConvertTo-Json -Depth 10

if ($PrintOnly) {
    Write-Host "Release package   : $ReleasePackageName"
    Write-Host "Release fingerprint: $ReleaseFingerprint"
    if (-not [string]::IsNullOrWhiteSpace($StagingFingerprint)) {
        Write-Host "Staging package   : $StagingPackageName"
        Write-Host "Staging fingerprint: $StagingFingerprint"
    }
    Write-Host ""
    Write-Host $jsonOut
    exit 0
}

# NEVER use `Set-Content -Encoding UTF8` here. On Windows PowerShell 5.1 that
# writes a UTF-8 BOM (EF BB BF), and Google's Digital Asset Links API refuses
# the file outright: "Could not parse statement list (not valid JSON)". A
# rejected statement list silently disables App Links verification for every
# android:autoVerify intent-filter in AndroidManifest.xml -- email
# verification links (/__/auth/action) and shared video links (/v/**) then
# open in the browser instead of the app, with no error anywhere.
[System.IO.File]::WriteAllText(
    $resolvedAssetLinksPath,
    $jsonOut,
    (New-Object System.Text.UTF8Encoding($false))
)

Write-Host "assetlinks.json updated."
Write-Host "Path                : $resolvedAssetLinksPath"
Write-Host "Release package      : $ReleasePackageName"
Write-Host "Release fingerprint  : $ReleaseFingerprint"
if (-not [string]::IsNullOrWhiteSpace($StagingFingerprint)) {
    Write-Host "Staging package      : $StagingPackageName"
    Write-Host "Staging fingerprint  : $StagingFingerprint"
}

exit 0
