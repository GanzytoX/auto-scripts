<#
.SYNOPSIS
    Checks, updates, installs, or repairs pnpm without mixing installation methods.
.DESCRIPTION
    -Check is read-only and exits with 10 when an update or repair is available.
    Without -Check the script asks before updating (or repairing) an existing installation;
    use -Install for a missing one. -InstallMethod is only used with -Install.
    Exit status: 0 up to date or updated, 1 error, 2 usage, 10 update available (-Check).
#>

[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$Update,
    [switch]$Install,
    [switch]$Yes,
    [ValidateSet('Standalone', 'Npm', 'Corepack')]
    [string]$InstallMethod = 'Standalone'
)

. "$PSScriptRoot\lib\common.ps1"
Initialize-ScriptEnvironment -Clear

if ($Check -and ($Update -or $Install)) {
    Write-ErrorMessage "-Check cannot be combined with -Update or -Install."
    exit 2
}
if ($Yes -and $Check) {
    Write-ErrorMessage "-Yes cannot be combined with -Check."
    exit 2
}
if ($Update -and $Install) {
    Write-ErrorMessage "Choose either -Update or -Install, not both."
    exit 2
}

function Get-PnpmInstallationMethod {
    $path = Get-CommandPath pnpm
    if (-not $path) { return 'None' }

    if (Test-PathUnder $path $env:PNPM_HOME) { return 'Standalone' }
    if ($env:LOCALAPPDATA -and (Test-PathUnder $path (Join-Path $env:LOCALAPPDATA 'pnpm'))) { return 'Standalone' }
    if ($path -match '(?i)[\\/]scoop[\\/]') { return 'Scoop' }

    # The global npm prefix may be customised, so ask npm instead of assuming %APPDATA%\npm.
    $npmPrefixes = [System.Collections.Generic.List[string]]::new()
    if ($env:APPDATA) { $npmPrefixes.Add((Join-Path $env:APPDATA 'npm')) }
    if (Test-CommandAvailable npm) {
        $prefix = (& npm prefix --global 2>$null | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and $prefix) { $npmPrefixes.Add($prefix) }
    }
    foreach ($prefix in $npmPrefixes) {
        if (Test-PathUnder $path $prefix) { return 'Npm' }
    }

    if ([IO.Path]::GetExtension($path) -in @('.cmd', '.ps1')) {
        $shimContent = Get-Content -LiteralPath $path -Raw -ErrorAction SilentlyContinue
        if ($shimContent -match '(?i)corepack') {
            return 'Corepack'
        }
    }
    return 'Unknown'
}

function Invoke-StandalonePnpmInstaller {
    $installerPath = Join-Path ([IO.Path]::GetTempPath()) ("pnpm-install-{0}.ps1" -f [Guid]::NewGuid())
    try {
        Invoke-WebRequest -Uri "https://get.pnpm.io/install.ps1" -OutFile $installerPath -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
        $powerShellPath = (Get-Process -Id $PID).Path
        & $powerShellPath -NoProfile -ExecutionPolicy Bypass -File $installerPath
        return $LASTEXITCODE -eq 0
    }
    catch {
        Write-ErrorMessage "The standalone pnpm installer failed: $($_.Exception.Message)"
        return $false
    }
    finally {
        Remove-Item -LiteralPath $installerPath -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-PnpmOperation {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][Version]$TargetVersion,
        [switch]$Repair
    )

    switch ($Method) {
        'Npm' {
            if (-not (Test-CommandAvailable npm)) {
                Write-ErrorMessage "This pnpm installation is managed by npm, but npm is unavailable."
                return $false
            }
            & npm install --global "pnpm@$TargetVersion"
            return ($LASTEXITCODE -eq 0)
        }
        'Scoop' {
            if (-not (Test-CommandAvailable scoop)) {
                Write-ErrorMessage "This pnpm installation is managed by Scoop, but Scoop is unavailable."
                return $false
            }
            & scoop update pnpm
            return ($LASTEXITCODE -eq 0)
        }
        'Corepack' {
            if (-not (Test-CommandAvailable corepack)) {
                Write-ErrorMessage "This pnpm installation is managed by Corepack, but Corepack is unavailable."
                Write-Host "Node.js 25 and newer no longer bundle Corepack, so the old pnpm shims next to node.exe are stale." -ForegroundColor $script:ColorMuted
                Write-Host "To fix it, remove those shims (needs an Administrator shell) and reinstall pnpm:" -ForegroundColor $script:ColorMuted
                Write-Host "  Remove-Item (Join-Path (Split-Path (Get-Command node).Source) 'pnpm*'), (Join-Path (Split-Path (Get-Command node).Source) 'pnpx*') -Force" -ForegroundColor $script:ColorMuted
                Write-Host "  .\win\manage-pnpm.ps1 -Install -InstallMethod Standalone" -ForegroundColor $script:ColorMuted
                return $false
            }
            & corepack install --global "pnpm@$TargetVersion"
            return ($LASTEXITCODE -eq 0)
        }
        'Standalone' {
            if (-not $Repair -and (Test-CommandAvailable pnpm)) {
                $temporaryDirectory = Join-Path ([IO.Path]::GetTempPath()) ("pnpm-self-update-{0}" -f [Guid]::NewGuid())
                New-Item -ItemType Directory -Path $temporaryDirectory -ErrorAction Stop | Out-Null
                try {
                    Push-Location $temporaryDirectory
                    & pnpm self-update "$TargetVersion"
                    return ($LASTEXITCODE -eq 0)
                }
                finally {
                    Pop-Location
                    Remove-Item -LiteralPath $temporaryDirectory -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
            return (Invoke-StandalonePnpmInstaller)
        }
        default {
            Write-ErrorMessage "The active pnpm installation method could not be identified safely."
            return $false
        }
    }
}

Write-Section "=== pnpm Manager ==="

$pnpmAvailable = Test-CommandAvailable pnpm
$currentVersion = $null
$pnpmWorks = $false
$method = if ($pnpmAvailable) { Get-PnpmInstallationMethod } else { 'None' }

if ($pnpmAvailable) {
    $currentText = (& pnpm --version 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -eq 0 -and $currentText) {
        try {
            $currentVersion = ConvertTo-VersionNumber $currentText
            $pnpmWorks = $true
        }
        catch {}
    }
}

try {
    $latestResponse = Get-RemoteJson -Uri "https://registry.npmjs.org/pnpm/latest"
    $latestVersion = ConvertTo-VersionNumber ([string]$latestResponse.version)
}
catch {
    Write-ErrorMessage "Could not retrieve the latest pnpm version: $($_.Exception.Message)"
    exit 1
}

Write-Host "Executable:          $(if ($pnpmAvailable) { Get-CommandPath pnpm } else { 'not found' })" -ForegroundColor $script:ColorMuted
Write-Host "Installation method: $method" -ForegroundColor $script:ColorMuted
Write-Host "Current version:     $(if ($currentVersion) { $currentVersion } else { 'unavailable' })" -ForegroundColor $script:ColorMuted
Write-Host "Latest version:      $latestVersion" -ForegroundColor $script:ColorMuted

if (-not $pnpmAvailable) {
    if (-not $Install) {
        Write-WarningMessage "pnpm is not installed. Use -Install and optionally -InstallMethod to install it explicitly."
        exit 1
    }
    $method = $InstallMethod
}
else {
    if ($Install) {
        Write-WarningMessage "pnpm is already installed; -InstallMethod $InstallMethod is ignored and the existing method ($method) is used."
    }
    if (-not $pnpmWorks) {
        if ($Check) {
            Write-WarningMessage "pnpm is installed but not working. Latest available version: $latestVersion"
            exit $script:ExitUpdateAvailable
        }
    }
    elseif ($currentVersion -ge $latestVersion) {
        Write-Success "pnpm is already up to date."
        exit 0
    }
    elseif ($Check) {
        Write-WarningMessage "A newer pnpm version is available: $currentVersion -> $latestVersion"
        exit $script:ExitUpdateAvailable
    }
}

if ($method -eq 'Unknown' -or $method -eq 'None') {
    Write-ErrorMessage "The pnpm installation method could not be determined safely."
    exit 1
}

$action = if ($Install) { 'Install' } elseif ($pnpmWorks) { 'Update' } else { 'Repair' }
if (-not (Confirm-Action -Prompt "$action pnpm $latestVersion using ${method}?" -Yes:$Yes)) {
    Write-Success "No packages were changed."
    exit 0
}

$operationSucceeded = Invoke-PnpmOperation -Method $method -TargetVersion $latestVersion -Repair:(-not $pnpmWorks)
if (-not $operationSucceeded) {
    Write-ErrorMessage "$action failed. No alternative installation method was attempted."
    exit 1
}

$newText = if (Test-CommandAvailable pnpm) { (& pnpm --version 2>$null | Out-String).Trim() } else { $null }
if ($newText) {
    try {
        $newVersion = ConvertTo-VersionNumber $newText
        if ($newVersion -ge $latestVersion) {
            Write-Success "pnpm is ready. Active version: $newVersion"
            exit 0
        }
    }
    catch {}
}

Write-Success "$action completed. Open a new terminal and run 'pnpm --version' to verify the active version."
