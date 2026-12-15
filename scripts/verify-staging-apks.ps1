param(
    [string]$Sdk = $env:ANDROID_HOME,
    [ValidateSet("debug", "profile")]
    [string[]]$Modes = @("debug", "profile"),
    [string]$PreviousProfileApk
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
if (!$Sdk) { $Sdk = $env:ANDROID_SDK_ROOT }
if (!$Sdk) { $Sdk = Join-Path $env:LOCALAPPDATA "Android\Sdk" }
$tools = Get-ChildItem (Join-Path $Sdk "build-tools") -Directory |
    Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' } |
    Sort-Object { [version]$_.Name } -Descending |
    Select-Object -First 1
if (!$tools) { throw "Android build-tools missing" }
$manifest = Get-Content -LiteralPath (Join-Path $root 'pubspec.yaml') -Raw
if ($manifest -notmatch '(?m)^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$') {
    throw "Missing explicit version in pubspec.yaml"
}
$expected = "package: name='org.adfoot.app.staging' versionCode='$($Matches[2])' versionName='$($Matches[1])'"
$versionCode = [int]$Matches[2]
$checks = Get-Content -LiteralPath (Join-Path $root 'scripts/aab-content-expectations.json') -Encoding UTF8 -Raw | ConvertFrom-Json
$texts = @($checks.mustContain | Where-Object { $_.PSObject.Properties['staging'] -and $_.staging } |
    ForEach-Object { $_.text })
if ($checks.forVersionCode -ne $versionCode -or !$texts.Count) {
    throw 'Review the staging witnesses for this version in scripts/aab-content-expectations.json'
}
Add-Type -AssemblyName System.IO.Compression.FileSystem
function Test-StagingDartPayload([string]$Path, [string]$Mode) {
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $pattern = if ($Mode -eq 'profile') { 'lib/*/libapp.so' } else { 'assets/flutter_assets/kernel_blob.bin' }
        $payloads = @($zip.Entries | Where-Object { $_.FullName -like $pattern })
        if (!$payloads.Count) { throw "Missing Dart payload in $Path" }
        $latin = [Text.Encoding]::GetEncoding(28591)
        foreach ($payload in $payloads) {
            $stream = $payload.Open()
            $buffer = [IO.MemoryStream]::new()
            try {
                $stream.CopyTo($buffer)
                $data = $latin.GetString($buffer.ToArray())
            } finally {
                $stream.Dispose()
                $buffer.Dispose()
            }
            foreach ($text in ($texts + 'adfoot-staging')) {
                if (!$data.Contains($text) -and
                    !$data.Contains($latin.GetString([Text.Encoding]::UTF8.GetBytes($text))) -and
                    !$data.Contains($latin.GetString([Text.Encoding]::Unicode.GetBytes($text)))) {
                    throw "Expected staging code missing in $($payload.FullName)"
                }
            }
            Write-Output "Verified $($payload.FullName)"
        }
    } finally {
        $zip.Dispose()
    }
}
$links = Get-Content -LiteralPath (Join-Path $root 'config/assetlinks.staging.json') -Raw | ConvertFrom-Json
$allowed = @($links | Where-Object { $_.target.package_name -eq 'org.adfoot.app.staging' } |
    ForEach-Object { $_.target.sha256_cert_fingerprints } | ForEach-Object { $_.Replace(':', '') })

function Get-StagingSignerDigest([string]$Path) {
    $result = & (Join-Path $tools.FullName "apksigner.bat") verify --print-certs $Path
    if ($LASTEXITCODE -ne 0) { throw "APK signature verification failed for $Path" }
    $digests = @($result | ForEach-Object {
        if ($_ -match '^Signer #\d+ certificate SHA-256 digest: ([a-f0-9]{64})$') { $Matches[1] }
    })
    if ($digests.Count -ne 1) { throw "Expected one signer for $Path" }
    return $digests[0]
}
foreach ($mode in $Modes) {
    $apk = Join-Path $root "build/app/outputs/flutter-apk/app-staging-$mode.apk"
    if (!(Test-Path -LiteralPath $apk -PathType Leaf)) { throw "Missing $apk" }
    $badging = & (Join-Path $tools.FullName "aapt.exe") dump badging $apk
    if ($LASTEXITCODE -ne 0 -or !($badging -like "$expected*")) {
        throw "Unexpected package or version in $apk. Expected $expected"
    }
    $signer = Get-StagingSignerDigest $apk
    Test-StagingDartPayload $apk $mode
    if ($mode -eq 'profile') {
        if ($signer -notin $allowed) { throw "Profile certificate missing from staging asset links" }
        if ($PreviousProfileApk -and $signer -ne (Get-StagingSignerDigest $PreviousProfileApk)) {
            throw "Profile signer changed since the previous build"
        }
    }
    Write-Output "$mode $expected"
    Write-Output "SHA256 $((Get-FileHash -LiteralPath $apk -Algorithm SHA256).Hash)"
}
