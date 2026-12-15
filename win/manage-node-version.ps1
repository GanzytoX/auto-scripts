<#
.SYNOPSIS
    Displays Node.js environment details and optionally updates the active major line.
.DESCRIPTION
    The default mode is read-only (-Check is an explicit alias). It exits with 10 when a newer
    patch of the active major line exists. Use -Update to install it with the detected manager;
    -Yes confirms non-interactively and requires -Update.
    Exit status: 0 up to date or updated, 1 error, 2 usage, 10 update available (read-only mode).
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
if ($Yes -and -not $Update) {
    Write-ErrorMessage "-Yes can only be used together with -Update."
    exit 2
}

function Get-NodeEnvironment {
    if (-not (Test-CommandAvailable node)) { return $null }

    $version = (& node --version 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $version) { return $null }

    # One extra process launch instead of five.
    $details = $null
    $json = (& node -p "JSON.stringify({a:process.arch,p:process.platform,v8:process.versions.v8,uv:process.versions.uv,ssl:process.versions.openssl})" 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -eq 0 -and $json) {
        try { $details = $json | ConvertFrom-Json -ErrorAction Stop } catch {}
    }

    return [PSCustomObject]@{
        Version      = ConvertTo-VersionNumber $version
        RawVersion   = $version
        Path         = Get-CommandPath node
        Architecture = if ($details) { $details.a } else { '' }
        Platform     = if ($details) { $details.p } else { '' }
        V8           = if ($details) { $details.v8 } else { '' }
        Libuv        = if ($details) { $details.uv } else { '' }
        OpenSsl      = if ($details) { $details.ssl } else { '' }
    }
}

function Get-WingetNodePackageId {
    if (-not (Test-CommandAvailable winget)) { return $null }

    foreach ($candidate in @('OpenJS.NodeJS.LTS', 'OpenJS.NodeJS')) {
        $output = (& winget list --id $candidate --exact --accept-source-agreements --disable-interactivity 2>$null | Out-String)
        if ($LASTEXITCODE -eq 0 -and $output -match [Regex]::Escape($candidate)) {
            return $candidate
        }
    }
    return $null
}

function Test-WingetVersionAvailable {
    param(
        [Parameter(Mandatory)][string]$PackageId,
        [Parameter(Mandatory)][string]$Version
    )

    if (-not (Test-CommandAvailable winget)) { return $false }

    $output = (& winget show --id $PackageId --versions --exact --accept-source-agreements --disable-interactivity 2>$null | Out-String)
    if ($LASTEXITCODE -ne 0 -or -not $output) { return $false }

    $escapedVersion = [Regex]::Escape($Version)
    return [bool]($output -match "(?m)^\s*$escapedVersion\s*$")
}

# Reloads PATH from the registry so a freshly installed node.exe is visible in this session.
function Update-SessionPath {
    $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $user = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = (@($machine, $user) | Where-Object { $_ }) -join ';'
}

function Invoke-OfficialNodeInstaller {
    param(
        [Parameter(Mandatory)][Version]$TargetVersion,
        [Parameter(Mandatory)][string]$Architecture
    )

    $archString = switch ($Architecture) {
        'arm64' { 'arm64' }
        'ia32'  { 'x86' }
        'x86'   { 'x86' }
        default { 'x64' }
    }

    $fileName = "node-v$TargetVersion-$archString.msi"
    $baseUrl = "https://nodejs.org/dist/v$TargetVersion"
    $installerPath = Join-Path ([IO.Path]::GetTempPath()) ("{0}-{1}.msi" -f [IO.Path]::GetFileNameWithoutExtension($fileName), [Guid]::NewGuid())

    try {
        # The checksum list is fetched first so that nothing unverified is ever executed.
        $sumsText = [string](Invoke-RestMethod -Uri "$baseUrl/SHASUMS256.txt" -TimeoutSec 20 -ErrorAction Stop)
        $match = [Regex]::Match($sumsText, "(?m)^([0-9a-fA-F]{64})\s+\*?$([Regex]::Escape($fileName))\s*$")
        if (-not $match.Success) {
            Write-ErrorMessage "No published checksum was found for $fileName; refusing to run an unverified installer."
            return $false
        }
        $expectedHash = $match.Groups[1].Value

        Write-Host "Downloading $fileName from nodejs.org..." -ForegroundColor $script:ColorMuted
        Invoke-WebRequest -Uri "$baseUrl/$fileName" -OutFile $installerPath -UseBasicParsing -TimeoutSec 300 -ErrorAction Stop

        $actualHash = (Get-FileHash -LiteralPath $installerPath -Algorithm SHA256).Hash
        if ($actualHash -ine $expectedHash) {
            Write-ErrorMessage "Checksum mismatch for $fileName (expected $expectedHash, got $actualHash). The installer was not run."
            return $false
        }

        Write-Host "Checksum verified. Running Node.js installer..." -ForegroundColor $script:ColorMuted
        $process = Start-Process -FilePath "msiexec.exe" -ArgumentList @('/i', "`"$installerPath`"", '/passive', '/norestart') -Wait -PassThru
        switch ($process.ExitCode) {
            0       { return $true }
            3010    { Write-WarningMessage "Node.js was installed, but Windows needs a restart to finish."; return $true }
            1641    { Write-WarningMessage "Node.js was installed and a restart was started by the installer."; return $true }
            1602    { Write-WarningMessage "The installation was cancelled."; return $false }
            default { Write-ErrorMessage "The Node.js installer exited with code $($process.ExitCode)."; return $false }
        }
    }
    catch {
        Write-ErrorMessage "The Node.js MSI installer failed: $($_.Exception.Message)"
        return $false
    }
    finally {
        Remove-Item -LiteralPath $installerPath -Force -ErrorAction SilentlyContinue
    }
}

# Detects which tool owns the active node.exe. Winget is only queried (slow) when the
# executable lives in the standard installer folder.
function Get-NodeManager {
    param([Parameter(Mandatory)][string]$NodePath)

    $result = { param($name, $id) [PSCustomObject]@{ Name = $name; PackageId = $id } }

    if ((Test-PathUnder $NodePath $env:PNPM_HOME) -or $NodePath -match '(?i)[\\/]pnpm[\\/]') { return & $result 'pnpm' $null }
    if ($NodePath -match '(?i)[\\/]\.fnm[\\/]|fnm_multishells') { return & $result 'fnm' $null }
    if ((Test-PathUnder $NodePath $env:NVM_SYMLINK) -or (Test-PathUnder $NodePath $env:NVM_HOME)) { return & $result 'nvm-windows' $null }
    if (Test-PathUnder $NodePath $env:VOLTA_HOME) { return & $result 'Volta' $null }
    if ($NodePath -match '(?i)[\\/]scoop[\\/]') { return & $result 'Scoop' $null }
    if ($env:ChocolateyInstall -and (Test-PathUnder $NodePath $env:ChocolateyInstall)) { return & $result 'Chocolatey' $null }

    foreach ($programRoot in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ($programRoot -and (Test-PathUnder $NodePath (Join-Path $programRoot 'nodejs'))) {
            $wingetId = Get-WingetNodePackageId
            if ($wingetId) { return & $result 'Winget' $wingetId }
            return & $result 'Installer' $null
        }
    }
    return & $result 'Unknown' $null
}

function Get-OptionalCommandVersion {
    param([Parameter(Mandatory)][string]$Name)
    if (-not (Test-CommandAvailable $Name)) { return 'not installed' }
    $value = (& $Name --version 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $value) { return 'not working' }
    return $value
}

Write-Section "=== Node.js Environment and Version ==="

try {
    $environment = Get-NodeEnvironment
}
catch {
    Write-ErrorMessage "Could not inspect Node.js: $($_.Exception.Message)"
    exit 1
}

if (-not $environment) {
    Write-ErrorMessage "Node.js is not installed or is not working."
    exit 1
}

$manager = Get-NodeManager -NodePath $environment.Path
$npmVersion = Get-OptionalCommandVersion npm
$pnpmVersion = Get-OptionalCommandVersion pnpm

Write-Host "Node.js version: $($environment.RawVersion) ($($environment.Platform) $($environment.Architecture))" -ForegroundColor $script:ColorSuccess
Write-Host "Executable:      $($environment.Path)" -ForegroundColor $script:ColorMuted
Write-Host "Manager:         $($manager.Name)" -ForegroundColor $script:ColorMuted
Write-Host "V8:              $($environment.V8)" -ForegroundColor $script:ColorMuted
Write-Host "libuv:           $($environment.Libuv)" -ForegroundColor $script:ColorMuted
Write-Host "OpenSSL:         $($environment.OpenSsl)" -ForegroundColor $script:ColorMuted
Write-Host "npm:             $npmVersion" -ForegroundColor $script:ColorMuted
Write-Host "pnpm:            $pnpmVersion" -ForegroundColor $script:ColorMuted

try {
    Write-Host ""
    Write-Host "Fetching release information from nodejs.org..." -ForegroundColor $script:ColorMuted
    # Ignore pre-release entries (alpha/beta/rc/nightly) such as v27.0.0-alpha.0.1.0
    $releases = @(Get-RemoteJson -Uri "https://nodejs.org/dist/index.json" |
        Where-Object { [string]$_.version -match '^v\d+\.\d+\.\d+$' })
    if ($releases.Count -eq 0) { throw "The release list is empty." }

    $latestCurrent = $releases[0]
    $latestLts = $releases | Where-Object { $_.lts } | Select-Object -First 1
    $latestSameMajor = $releases |
        Where-Object { $_.version -match "^v$($environment.Version.Major)\." } |
        Select-Object -First 1

    if (-not $latestLts -or -not $latestSameMajor) {
        throw "Required release information is missing."
    }

    $targetVersion = ConvertTo-VersionNumber ([string]$latestSameMajor.version)
    $currentRelease = ConvertTo-VersionNumber ([string]$latestCurrent.version)
    $ltsRelease = ConvertTo-VersionNumber ([string]$latestLts.version)
}
catch {
    Write-ErrorMessage "Could not process Node.js release information: $($_.Exception.Message)"
    exit 1
}

Write-Host ""
Write-Host "Latest LTS:          v$ltsRelease ($($latestLts.lts))" -ForegroundColor $script:ColorSuccess
Write-Host "Latest Current:      v$currentRelease" -ForegroundColor $script:ColorPrimary
Write-Host "Latest v$($environment.Version.Major) patch: v$targetVersion" -ForegroundColor $script:ColorMuted

if ($ltsRelease.Major -gt $environment.Version.Major) {
    Write-WarningMessage "A newer LTS line exists (v$($ltsRelease.Major)). This script only updates within v$($environment.Version.Major)."
}

if ($environment.Version -ge $targetVersion) {
    Write-Success "Node.js v$($environment.Version.Major) is already up to date."
    exit 0
}

# Winget may lag behind nodejs.org; fall back to the official (checksum-verified) MSI then.
$useDirectInstaller = $false
if ($manager.Name -eq 'Installer') {
    $useDirectInstaller = $true
}
elseif ($manager.Name -eq 'Winget' -and $manager.PackageId) {
    if (-not (Test-WingetVersionAvailable -PackageId $manager.PackageId -Version "$targetVersion")) {
        Write-WarningMessage "Node.js v$targetVersion is available on nodejs.org, but is not yet available in Winget."
        $useDirectInstaller = $true
    }
}

if (-not $Update) {
    Write-WarningMessage "A newer v$($environment.Version.Major) patch is available: $($environment.Version) -> $targetVersion"
    Write-Host "Run this script with -Update to install it with the detected manager." -ForegroundColor $script:ColorMuted
    exit $script:ExitUpdateAvailable
}

switch ($manager.Name) {
    'Unknown' {
        Write-ErrorMessage "Node.js is not managed by a supported manager (path: $($environment.Path)); nothing was changed."
        exit 1
    }
    'Scoop' {
        Write-ErrorMessage "Node.js is managed by Scoop, which cannot pin a patch version. Run 'scoop update nodejs' yourself."
        exit 1
    }
    'Chocolatey' {
        Write-ErrorMessage "Node.js is managed by Chocolatey, which cannot pin a patch version. Run 'choco upgrade nodejs' (or nodejs-lts) yourself."
        exit 1
    }
}

$promptText = if ($useDirectInstaller) {
    "Install Node.js $targetVersion directly from nodejs.org (MSI)?"
}
else {
    "Install Node.js $targetVersion using $($manager.Name)?"
}

if (-not (Confirm-Action -Prompt $promptText -Yes:$Yes)) {
    Write-Success "No packages were changed."
    exit 0
}

$updateSucceeded = $false
if ($useDirectInstaller) {
    $updateSucceeded = Invoke-OfficialNodeInstaller -TargetVersion $targetVersion -Architecture $environment.Architecture
}
else {
    switch ($manager.Name) {
        'pnpm' {
            if (-not (Test-CommandAvailable pnpm)) {
                Write-ErrorMessage "Node.js is managed by pnpm, but pnpm is unavailable."
                break
            }
            & pnpm runtime set node "$targetVersion" --global
            $updateSucceeded = $LASTEXITCODE -eq 0
        }
        'fnm' {
            if (-not (Test-CommandAvailable fnm)) {
                Write-ErrorMessage "Node.js is managed by fnm, but fnm is unavailable."
                break
            }
            & fnm install "$targetVersion"
            if ($LASTEXITCODE -eq 0) {
                & fnm default "$targetVersion"
                $updateSucceeded = $LASTEXITCODE -eq 0
            }
        }
        'nvm-windows' {
            if (-not (Test-CommandAvailable nvm)) {
                Write-ErrorMessage "Node.js is managed by nvm-windows, but nvm is unavailable."
                break
            }
            & nvm install "$targetVersion"
            if ($LASTEXITCODE -eq 0) {
                & nvm use "$targetVersion"
                $updateSucceeded = $LASTEXITCODE -eq 0
            }
        }
        'Volta' {
            if (-not (Test-CommandAvailable volta)) {
                Write-ErrorMessage "Node.js is managed by Volta, but Volta is unavailable."
                break
            }
            & volta install "node@$targetVersion"
            $updateSucceeded = $LASTEXITCODE -eq 0
        }
        'Winget' {
            & winget upgrade --id $manager.PackageId --exact --version "$targetVersion" --accept-package-agreements --accept-source-agreements --disable-interactivity
            $updateSucceeded = $LASTEXITCODE -eq 0
        }
    }
}

if (-not $updateSucceeded) {
    $methodName = if ($useDirectInstaller) { 'official installer' } else { $manager.Name }
    Write-ErrorMessage "Node.js could not be updated through $methodName."
    exit 1
}

# Verify what is actually active now (PATH is reloaded so a new node.exe is visible).
Update-SessionPath
$activeText = if (Test-CommandAvailable node) { (& node --version 2>$null | Out-String).Trim() } else { '' }
if ($activeText -eq "v$targetVersion") {
    Write-Success "Node.js $targetVersion is now active."
    exit 0
}

if ($manager.Name -in @('fnm', 'nvm-windows', 'Volta')) {
    Write-WarningMessage "Node.js $targetVersion was installed, but this terminal still reports '$activeText'. Open a new terminal to use it."
    exit 0
}

Write-ErrorMessage "Node.js $targetVersion was installed, but the active version is '$activeText'. Check your PATH and open a new terminal."
exit 1
