<#
.SYNOPSIS
    Checks and optionally installs Windows application updates.
.DESCRIPTION
    Uses Winget for desktop and Microsoft Store applications, and npm/pnpm for global
    Node.js packages. The default mode is read-only. npm and pnpm themselves are not
    handled here: use manage-npm.ps1 and manage-pnpm.ps1 for them.
#>

[CmdletBinding()]
param(
    [switch]$Update,
    [switch]$Yes,
    [switch]$Inventory,
    [switch]$IncludeUnknown
)

. "$PSScriptRoot\lib\common.ps1"
Initialize-ScriptEnvironment -Clear

if ($Yes -and -not $Update) {
    Write-ErrorMessage "-Yes can only be used together with -Update."
    exit 2
}

# Winget exit codes (signed Int32 form of 0x8A15xxxx).
$script:WingetNoApplicationsFound = -1978335212  # 0x8A150014: nothing matched (no upgrades available)
$script:WingetUpdateNotApplicable = -1978335189  # 0x8A15002B: package skipped, not applicable

# Packages updated by their own dedicated scripts.
$script:SelfManagedPackages = @('npm', 'pnpm', 'corepack')

$script:FailLog = [System.Collections.Generic.List[string]]::new()

function Add-Failure {
    param([Parameter(Mandatory)][string]$Message)
    $script:FailLog.Add($Message)
    Write-ErrorMessage "  FAILED: $Message"
}

# Runs winget in a UAC-elevated window and returns its exit code. The window stays open
# until Enter is pressed so the user can read the result.
function Invoke-ElevatedWinget {
    param([Parameter(Mandatory)][string[]]$WingetArguments)

    $powerShellPath = (Get-Process -Id $PID).Path
    $command = "winget $($WingetArguments -join ' '); `$code = `$LASTEXITCODE; Read-Host 'Press Enter to close this window'; exit `$code"
    $processArguments = @('-NoProfile', '-Command', ('"{0}"' -f ($command -replace '"', '\"')))

    try {
        $process = Start-Process -FilePath $powerShellPath -ArgumentList $processArguments -Verb RunAs -Wait -PassThru -ErrorAction Stop
        return $process.ExitCode
    }
    catch {
        Write-ErrorMessage "Administrator elevation failed or was cancelled: $($_.Exception.Message)"
        return 1
    }
}

# Returns outdated global packages for npm or pnpm as Name/Current/Latest objects.
function Get-GlobalPackageUpdates {
    param([Parameter(Mandatory)][ValidateSet('npm', 'pnpm')][string]$Manager)

    if (-not (Test-CommandAvailable $Manager)) { return @() }

    $arguments = if ($Manager -eq 'npm') {
        @('outdated', '--global', '--json')
    }
    else {
        @('outdated', '--global', '--format', 'json')
    }

    # Both managers exit non-zero when updates are found, so the exit code is not an error signal.
    $query = Invoke-NativeCapture -Command $Manager -Arguments $arguments
    if (-not $query.Output) {
        if ($query.ExitCode -ne 0 -and $query.Error) {
            Write-WarningMessage "$Manager could not check global updates: $($query.Error)"
        }
        return @()
    }

    try {
        $payload = $query.Output | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        Write-WarningMessage "$Manager returned invalid update data: $($_.Exception.Message)"
        return @()
    }

    $updates = [System.Collections.Generic.List[object]]::new()
    foreach ($property in $payload.PSObject.Properties) {
        if ($property.Name -in $script:SelfManagedPackages) { continue }

        $metadata = $property.Value
        $currentProperty = $metadata.PSObject.Properties['current']
        $latestProperty = $metadata.PSObject.Properties['latest']
        if (-not $currentProperty -or -not $latestProperty) { continue }
        if (-not $currentProperty.Value -or -not $latestProperty.Value) { continue }
        if ([string]$currentProperty.Value -eq [string]$latestProperty.Value) { continue }

        $updates.Add([PSCustomObject]@{
            Manager = $Manager
            Name    = $property.Name
            Current = [string]$currentProperty.Value
            Latest  = [string]$latestProperty.Value
        })
    }
    return @($updates)
}

function Show-WingetInventory {
    if (-not (Test-CommandAvailable winget)) {
        Write-WarningMessage "Winget is not installed or is not available in PATH."
        return
    }

    Write-Section "--- Installed applications reported by Winget ---"
    & winget list --accept-source-agreements --disable-interactivity | Out-Host
    if ($LASTEXITCODE -ne 0) {
        Write-WarningMessage "Winget inventory exited with code $LASTEXITCODE."
    }
    Write-Host ""
}

# Returns 'unavailable', 'none', 'available' or 'error'.
function Show-WingetUpdates {
    if (-not (Test-CommandAvailable winget)) {
        Write-WarningMessage "Winget is unavailable; desktop and Store updates cannot be checked."
        return 'unavailable'
    }

    $arguments = @('list', '--upgrade-available', '--accept-source-agreements', '--disable-interactivity')
    if ($IncludeUnknown) { $arguments += '--include-unknown' }

    Write-Section "--- Winget and Microsoft Store updates ---"
    & winget @arguments | Out-Host
    $exitCode = $LASTEXITCODE
    Write-Host ""

    if ($exitCode -eq 0) { return 'available' }
    if ($exitCode -eq $script:WingetNoApplicationsFound) {
        Write-Success "No Winget or Microsoft Store updates were found."
        return 'none'
    }
    Write-WarningMessage "Winget update discovery exited with code $exitCode."
    return 'error'
}

Write-Section "=== Windows Application Updates ==="
Write-Host ""

if ($Inventory) {
    Show-WingetInventory
    $globalPackageScript = Join-Path $PSScriptRoot 'list-global-node-packages.ps1'
    if (Test-Path -LiteralPath $globalPackageScript) {
        $env:AUTO_SCRIPTS_NESTED = '1'
        try { & $globalPackageScript }
        finally { Remove-Item Env:\AUTO_SCRIPTS_NESTED -ErrorAction SilentlyContinue }
        Write-Host ""
    }
}

$wingetState = Show-WingetUpdates

$globalUpdates = [System.Collections.Generic.List[object]]::new()
foreach ($manager in 'npm', 'pnpm') {
    Write-Section "--- Global $manager updates ---"
    if (-not (Test-CommandAvailable $manager)) {
        Write-WarningMessage "$manager is not installed or is not available in PATH."
        continue
    }

    $managerUpdates = @(Get-GlobalPackageUpdates -Manager $manager)
    if ($managerUpdates.Count -eq 0) {
        Write-Success "No global $manager updates were found."
        continue
    }

    $managerUpdates | Format-Table Name, Current, Latest -AutoSize | Out-Host
    Write-WarningMessage "$($managerUpdates.Count) global $manager update(s) are available."
    foreach ($entry in $managerUpdates) { $globalUpdates.Add($entry) }
}
Write-Host "npm and pnpm themselves are updated with manage-npm.ps1 and manage-pnpm.ps1." -ForegroundColor $script:ColorMuted

if (-not $Update) {
    Write-Host ""
    Write-Success "Update check complete. No applications were changed."
    Write-Host "Run this script with -Update to install available updates." -ForegroundColor $script:ColorMuted
    exit 0
}

Write-Host ""
if ($wingetState -in @('available', 'error') -and
    (Confirm-Action -Prompt "Install all available Winget and Store updates?" -Yes:$Yes)) {
    $arguments = @('upgrade', '--all', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
    if ($IncludeUnknown) { $arguments += '--include-unknown' }

    & winget @arguments
    $exitCode = $LASTEXITCODE
    if ($exitCode -eq 0 -or $exitCode -eq $script:WingetNoApplicationsFound -or $exitCode -eq $script:WingetUpdateNotApplicable) {
        Write-Success "Winget updates completed."
    }
    else {
        $retried = $false
        if (-not (Test-IsAdministrator) -and
            (Confirm-Action -Prompt "Some packages (for example Microsoft.WSL) may need Administrator privileges. Retry the pending updates in an elevated window?" -Yes:$Yes)) {
            $retried = $true
            $exitCode = Invoke-ElevatedWinget -WingetArguments $arguments
        }

        if ($retried -and ($exitCode -eq 0 -or $exitCode -eq $script:WingetNoApplicationsFound -or $exitCode -eq $script:WingetUpdateNotApplicable)) {
            Write-Success "Winget updates completed in the elevated window."
        }
        else {
            $reason = if ($exitCode -eq -1978335188) { ' (one or more package updates failed; see the winget output above)' } else { '' }
            Add-Failure "winget upgrade --all exited with code $exitCode$reason"
        }
        Write-Host "Packages blocked by an installer-technology change need uninstall + install; PowerShell cannot update itself while running, so update it from another shell." -ForegroundColor $script:ColorMuted
    }
}

foreach ($package in $globalUpdates) {
    if (-not (Confirm-Action -Prompt "Update global $($package.Manager) package $($package.Name) from $($package.Current) to $($package.Latest)?" -Yes:$Yes)) {
        continue
    }

    if ($package.Manager -eq 'npm') {
        & npm install --global "$($package.Name)@$($package.Latest)"
    }
    else {
        & pnpm add --global "$($package.Name)@$($package.Latest)"
    }

    if ($LASTEXITCODE -eq 0) {
        Write-Success "Updated $($package.Manager) package $($package.Name)."
    }
    else {
        Add-Failure "$($package.Manager) package $($package.Name) exited with code $LASTEXITCODE"
    }
}

Write-Host ""
if ($script:FailLog.Count -gt 0) {
    Write-ErrorMessage "=== $($script:FailLog.Count) operation(s) FAILED ==="
    foreach ($entry in $script:FailLog) { Write-ErrorMessage "  - $entry" }
    Write-WarningMessage "Failed packages will show up again as outdated on the next run."
    exit 1
}

Write-Success "Application update process complete."
