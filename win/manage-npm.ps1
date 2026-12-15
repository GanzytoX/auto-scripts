<#
.SYNOPSIS
    Checks or updates the active npm installation.
.DESCRIPTION
    -Check is read-only and exits with 10 when an update (or repair) is available.
    Without -Check the script asks before updating; -Yes confirms non-interactively.
    -Update is accepted for symmetry with the other scripts and behaves like the default mode.
    Exit status: 0 up to date or updated, 1 error, 2 usage, 10 update available (-Check).
#>

[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$Update,
    [switch]$Yes
)

. "$PSScriptRoot\lib\common.ps1"
Initialize-ScriptEnvironment -Clear

if ($Check -and $Update) {
    Write-ErrorMessage "-Check cannot be combined with -Update."
    exit 2
}
if ($Yes -and $Check) {
    Write-ErrorMessage "-Yes cannot be combined with -Check."
    exit 2
}

# Identifies what installed the Node.js that provides the active npm.
function Get-NpmManager {
    param([Parameter(Mandatory)][string]$NpmPath)

    if (Test-PathUnder $NpmPath $env:PNPM_HOME) { return 'pnpm' }
    if ($NpmPath -match '(?i)[\\/]\.fnm[\\/]|fnm_multishells') { return 'fnm' }
    if ((Test-PathUnder $NpmPath $env:NVM_SYMLINK) -or (Test-PathUnder $NpmPath $env:NVM_HOME)) { return 'nvm-windows' }
    if (Test-PathUnder $NpmPath $env:VOLTA_HOME) { return 'Volta' }
    if ($NpmPath -match '(?i)[\\/]scoop[\\/]') { return 'Scoop' }
    if ($env:ChocolateyInstall -and (Test-PathUnder $NpmPath $env:ChocolateyInstall)) { return 'Chocolatey' }
    foreach ($programRoot in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ($programRoot -and (Test-PathUnder $NpmPath (Join-Path $programRoot 'nodejs'))) { return 'Node installer' }
    }
    return 'Unknown'
}

# Returns $true/$false when the active Node satisfies the npm release's engines.node range,
# or $null when it cannot be verified (no bundled semver).
function Test-NodeSatisfiesEngines {
    param(
        [Parameter(Mandatory)][string]$NpmPath,
        [Parameter(Mandatory)][string]$Range
    )

    $semverPath = Join-Path (Split-Path $NpmPath -Parent) 'node_modules\npm\node_modules\semver'
    if (-not (Test-Path -LiteralPath $semverPath) -or -not (Test-CommandAvailable node)) { return $null }

    $script = 'const s=require(process.argv[1]);process.stdout.write(String(s.satisfies(process.version,process.argv[2])))'
    $result = (& node -e $script $semverPath $Range 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { return $null }
    return $result -eq 'true'
}

Write-Section "=== npm Version Manager ==="

if (-not (Test-CommandAvailable npm)) {
    Write-ErrorMessage "npm is not installed or is not available in PATH."
    exit 1
}

$npmPath = Get-CommandPath npm
$manager = Get-NpmManager -NpmPath $npmPath

$currentText = (& npm --version 2>$null | Out-String).Trim()
$npmWorks = $false
$currentVersion = $null
if ($LASTEXITCODE -eq 0 -and $currentText) {
    try {
        $currentVersion = ConvertTo-VersionNumber $currentText
        $npmWorks = $true
    }
    catch {}
}

try {
    $latestResponse = Get-RemoteJson -Uri "https://registry.npmjs.org/npm/latest"
    $latestVersion = ConvertTo-VersionNumber ([string]$latestResponse.version)
}
catch {
    Write-ErrorMessage "Could not determine the latest npm version: $($_.Exception.Message)"
    exit 1
}

Write-Host "Executable:      $npmPath" -ForegroundColor $script:ColorMuted
Write-Host "Manager:         $manager" -ForegroundColor $script:ColorMuted
Write-Host "Current version: $(if ($npmWorks) { $currentVersion } else { 'unavailable' })" -ForegroundColor $script:ColorMuted
Write-Host "Latest version:  $latestVersion" -ForegroundColor $script:ColorMuted

if ($npmWorks -and $currentVersion -ge $latestVersion) {
    Write-Success "npm is already up to date."
    exit 0
}

if (-not $npmWorks) {
    Write-WarningMessage "The npm executable exists but could not report its version."
    if ($Check) {
        Write-WarningMessage "npm needs to be repaired. Latest available version: $latestVersion"
        exit $script:ExitUpdateAvailable
    }
    Write-ErrorMessage "npm is broken and cannot update itself. Reinstall Node.js using $manager."
    exit 1
}

# Do not move npm to a release that the active Node.js cannot run.
$enginesProperty = $latestResponse.PSObject.Properties['engines']
if ($enginesProperty -and $enginesProperty.Value) {
    $nodeRangeProperty = $enginesProperty.Value.PSObject.Properties['node']
    if ($nodeRangeProperty -and $nodeRangeProperty.Value) {
        $nodeRange = [string]$nodeRangeProperty.Value
        if ((Test-NodeSatisfiesEngines -NpmPath $npmPath -Range $nodeRange) -eq $false) {
            Write-WarningMessage "npm $latestVersion requires Node.js $nodeRange, which the active Node.js does not satisfy."
            Write-Host "Update Node.js first (manage-node-version.ps1), then run this script again." -ForegroundColor $script:ColorMuted
            exit 0
        }
    }
}

if ($Check) {
    Write-WarningMessage "A newer npm version is available: $currentVersion -> $latestVersion"
    exit $script:ExitUpdateAvailable
}

if (-not (Confirm-Action -Prompt "Update npm to ${latestVersion}?" -Yes:$Yes)) {
    Write-Success "No packages were changed."
    exit 0
}

& npm install --global "npm@$latestVersion"
if ($LASTEXITCODE -ne 0) {
    Write-ErrorMessage "npm exited with code $LASTEXITCODE while updating itself."
    exit 1
}

$newText = (& npm --version 2>$null | Out-String).Trim()
try {
    $newVersion = ConvertTo-VersionNumber $newText
}
catch {
    Write-ErrorMessage "npm completed the update but the active version could not be verified."
    exit 1
}

if ($newVersion -lt $latestVersion) {
    Write-ErrorMessage "npm is still older than expected after the update: $newVersion"
    $prefix = (& npm prefix --global 2>$null | Out-String).Trim()
    if ($prefix -and -not (Test-PathUnder $npmPath $prefix)) {
        Write-Host "npm was installed under '$prefix', but the active npm is '$npmPath'." -ForegroundColor $script:ColorMuted
        Write-Host "Put '$prefix' before the Node.js folder in PATH, or open a new terminal and check 'npm --version'." -ForegroundColor $script:ColorMuted
    }
    exit 1
}

Write-Success "npm was updated successfully to $newVersion."
