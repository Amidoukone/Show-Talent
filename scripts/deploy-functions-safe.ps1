param(
  [Parameter(Mandatory = $false)]
  [string]$Environment = "production",
  [Parameter(Mandatory = $false)]
  [string]$Only = "functions",
  [Parameter(Mandatory = $false)]
  [string[]]$Functions = @(),
  [switch]$Sequential,
  [Parameter(Mandatory = $false)]
  [string]$Project,
  [Parameter(Mandatory = $false)]
  [int]$DiscoveryTimeoutSeconds = 60,
  [switch]$SkipValidation,
  # Required by the Firebase CLI itself whenever a function newly declares a
  # retry-on-failure policy (e.g. trackUploadedContractProof's retry: true) --
  # not a safety bypass of this script's own, which SkipValidation already
  # covers separately.
  [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Read-DotEnvFile {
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

    $key = $parts[0].Trim()
    $value = $parts[1].Trim()
    if ($key) {
      $result[$key] = $value
    }
  }

  return $result
}

function Merge-Maps {
  param(
    [Parameter(Mandatory = $true)]
    [hashtable]$Base,
    [Parameter(Mandatory = $true)]
    [hashtable]$Override
  )

  $merged = @{}
  foreach ($entry in $Base.GetEnumerator()) {
    $merged[$entry.Key] = $entry.Value
  }
  foreach ($entry in $Override.GetEnumerator()) {
    $merged[$entry.Key] = $entry.Value
  }
  return $merged
}

function Resolve-FirebaseProjectId {
  param(
    [Parameter(Mandatory = $true)]
    [string]$AliasOrProjectId,
    [Parameter(Mandatory = $true)]
    [string]$FirebasercPath
  )

  if (-not (Test-Path -LiteralPath $FirebasercPath)) {
    return $AliasOrProjectId
  }

  try {
    $firebaserc = Get-Content -LiteralPath $FirebasercPath -Raw | ConvertFrom-Json
    $projectAliases = @($firebaserc.projects.PSObject.Properties.Name)
    if ($projectAliases -contains $AliasOrProjectId) {
      return [string]$firebaserc.projects.$AliasOrProjectId
    }
  } catch {
    Write-Warning "Unable to resolve Firebase project alias from .firebaserc: $($_.Exception.Message)"
  }

  return $AliasOrProjectId
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$targetProject = if ([string]::IsNullOrWhiteSpace($Project)) { $Environment } else { $Project }
$functionsDir = Join-Path $repoRoot "functions"
$baseEnvPath = Join-Path $functionsDir ".env"
$envSpecificPath = Join-Path $functionsDir ".env.$Environment"
$firebasercPath = Join-Path $repoRoot ".firebaserc"
$effectiveEnv = Merge-Maps -Base (Read-DotEnvFile -Path $baseEnvPath) -Override (Read-DotEnvFile -Path $envSpecificPath)
$resolvedEnvProjectId = Resolve-FirebaseProjectId -AliasOrProjectId $Environment -FirebasercPath $firebasercPath
$resolvedProjectId = Resolve-FirebaseProjectId -AliasOrProjectId $targetProject -FirebasercPath $firebasercPath

if (
  -not [string]::IsNullOrWhiteSpace($resolvedEnvProjectId) -and
  -not [string]::IsNullOrWhiteSpace($resolvedProjectId) -and
  $resolvedEnvProjectId -ne $resolvedProjectId
) {
  throw "Project '$targetProject' ($resolvedProjectId) does not match -Environment '$Environment' ($resolvedEnvProjectId)."
}

$targetAliasEnvPath = Join-Path $functionsDir ".env.$targetProject"
$targetProjectIdEnvPath = if (-not [string]::IsNullOrWhiteSpace($resolvedProjectId)) {
  Join-Path $functionsDir ".env.$resolvedProjectId"
} else {
  ""
}
if (
  -not (Test-Path -LiteralPath $targetAliasEnvPath) -and
  ([string]::IsNullOrWhiteSpace($targetProjectIdEnvPath) -or -not (Test-Path -LiteralPath $targetProjectIdEnvPath))
) {
  throw "Firebase CLI loads functions/.env.$targetProject or functions/.env.$resolvedProjectId during deploy, but neither file exists. Pass the matching alias (e.g. -Project $Environment) or create the project-ID env file."
}

if (-not $SkipValidation) {
  & powershell -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "check-functions-env.ps1") -Environment $Environment
  if ($LASTEXITCODE -gt 0) {
    exit $LASTEXITCODE
  }
}

Write-Host "Deploy target : $targetProject"
if ($Functions.Count -gt 0) {
  Write-Host "Deploy scope  : selected functions ($($Functions -join ', '))"
  Write-Host "Sequential    : $Sequential"
} else {
  Write-Host "Deploy scope  : $Only"
}
Write-Host "Project ID    : $resolvedProjectId"
Write-Host "Discovery timeout : $DiscoveryTimeoutSeconds seconds"
Write-Host ""

$forceArgs = if ($Force) { @("--force") } else { @() }

Push-Location $repoRoot
try {
  Set-Item -Path Env:FUNCTIONS_DISCOVERY_TIMEOUT -Value ([string]$DiscoveryTimeoutSeconds)

  foreach ($entry in $effectiveEnv.GetEnumerator()) {
    Set-Item -Path ("Env:{0}" -f $entry.Key) -Value ([string]$entry.Value)
  }

  if (-not [string]::IsNullOrWhiteSpace($resolvedProjectId)) {
    Set-Item -Path Env:GCLOUD_PROJECT -Value $resolvedProjectId
  }

  if (
    -not [string]::IsNullOrWhiteSpace([string]$effectiveEnv["STORAGE_BUCKET"]) -and
    [string]::IsNullOrWhiteSpace($env:FIREBASE_CONFIG)
  ) {
    $firebaseConfig = @{
      projectId = $resolvedProjectId
      storageBucket = [string]$effectiveEnv["STORAGE_BUCKET"]
    } | ConvertTo-Json -Compress

    Set-Item -Path Env:FIREBASE_CONFIG -Value $firebaseConfig
  }

  if ($Functions.Count -gt 0) {
    $targets = @()
    foreach ($functionArg in $Functions) {
      if ([string]::IsNullOrWhiteSpace($functionArg)) {
        continue
      }

      foreach ($functionName in ($functionArg -split ",")) {
        if ([string]::IsNullOrWhiteSpace($functionName)) {
          continue
        }

        $trimmed = $functionName.Trim()
        if ($trimmed.StartsWith("functions:")) {
          $targets += $trimmed
        } else {
          $targets += "functions:$trimmed"
        }
      }
    }

    if ($targets.Count -eq 0) {
      throw "No valid function target provided in -Functions."
    }

    if ($Sequential) {
      foreach ($target in $targets) {
        Write-Host "Deploying target: $target"
        # One array splatted alone, not a mix of literal tokens and a second
        # splatted array: mixing the two against a native .cmd (not a
        # PowerShell cmdlet) is where --force stopped being forwarded
        # correctly and firebase.cmd's own arg parser saw "Too many
        # arguments" instead.
        $deployArgs = @("deploy", "--only", $target, "--project", $targetProject) + $forceArgs
        & firebase.cmd @deployArgs
        if ($LASTEXITCODE -gt 0) {
          exit $LASTEXITCODE
        }
      }
    } else {
      $joinedTargets = $targets -join ","
      $deployArgs = @("deploy", "--only", $joinedTargets, "--project", $targetProject) + $forceArgs
      & firebase.cmd @deployArgs
      if ($LASTEXITCODE -gt 0) {
        exit $LASTEXITCODE
      }
    }
  } else {
    $deployArgs = @("deploy", "--only", $Only, "--project", $targetProject) + $forceArgs
    & firebase.cmd @deployArgs
    if ($LASTEXITCODE -gt 0) {
      exit $LASTEXITCODE
    }
  }
} finally {
  Pop-Location
}
