<#
.SYNOPSIS
    Checks and optionally installs driver updates from Windows Update and Dell.
.DESCRIPTION
    The default mode is read-only. -Update requests installation, -Yes confirms all
    updates non-interactively, and -Restart explicitly permits a required restart.
    On Dell and Alienware computers the official Dell catalog is checked too (drivers,
    BIOS and installed Dell applications). BIOS and firmware updates always ask for
    their own confirmation, even with -Yes.
#>

[CmdletBinding()]
param(
    [switch]$Update,
    [switch]$Yes,
    [switch]$ListDevices,
    [switch]$Restart
)

. "$PSScriptRoot\lib\common.ps1"
. "$PSScriptRoot\lib\dell-catalog.ps1"
Initialize-ScriptEnvironment -Clear

if ($Yes -and -not $Update) {
    Write-ErrorMessage "-Yes can only be used together with -Update."
    exit 2
}
if ($Restart -and -not $Update) {
    Write-ErrorMessage "-Restart can only be used together with -Update."
    exit 2
}

if ($env:OS -ne 'Windows_NT') {
    Write-ErrorMessage "This script can only run on Windows."
    exit 1
}

function Start-ElevatedDriverManager {
    $powerShellPath = (Get-Process -Id $PID).Path
    $scriptArguments = '-Update'
    if ($Yes) { $scriptArguments += ' -Yes' }
    if ($Restart) { $scriptArguments += ' -Restart' }
    if ($ListDevices) { $scriptArguments += ' -ListDevices' }

    # The elevated window closes when the script ends, so keep it open until Enter is pressed
    # (otherwise the user never sees the result) and still propagate the exit code.
    $escapedPath = $PSCommandPath -replace "'", "''"
    $command = "& '$escapedPath' $scriptArguments; `$code = `$LASTEXITCODE; Read-Host 'Press Enter to close this window'; exit `$code"
    $arguments = @('-NoProfile', '-Command', ('"{0}"' -f ($command -replace '"', '\"')))

    try {
        $process = Start-Process -FilePath $powerShellPath -ArgumentList $arguments -Verb RunAs -Wait -PassThru -ErrorAction Stop
        return $process.ExitCode
    }
    catch {
        Write-ErrorMessage "Administrator elevation failed or was cancelled: $($_.Exception.Message)"
        return 1
    }
}

function Get-DriverUpdates {
    $session = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    # IsHidden=0: skip drivers the user (or Windows) deliberately hid, so they are not offered again.
    $result = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Driver'")

    $updates = [System.Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $result.Updates.Count; $index++) {
        $updates.Add($result.Updates.Item($index))
    }

    return [PSCustomObject]@{
        Session = $session
        Updates = @($updates)
    }
}

function Select-LatestDriverPerDevice {
    param([object[]]$Updates)

    # Keep only the newest offered version per device; updates without a hardware ID stay on their own.
    $groups = $Updates | Group-Object {
        if ($_.DriverHardwareID) { $_.DriverHardwareID } else { $_.Identity.UpdateID }
    }

    foreach ($group in $groups) {
        $ordered = @($group.Group | Sort-Object { $_.DriverVerDate } -Descending)
        for ($i = 1; $i -lt $ordered.Count; $i++) {
            Write-Host "Skipping older driver '$($ordered[$i].Title)' (newer version offered for the same device)." -ForegroundColor $script:ColorMuted
        }
        $ordered[0]
    }
}

function Show-DeviceInventory {
    if (-not (Get-Command Get-PnpDevice -ErrorAction SilentlyContinue)) {
        Write-WarningMessage "Get-PnpDevice is unavailable; the hardware inventory was skipped."
        return
    }

    Write-Section "--- Present hardware devices ---"
    $devices = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Sort-Object Class, FriendlyName)
    if ($devices.Count -eq 0) {
        Write-WarningMessage "No present devices could be enumerated."
        return
    }

    $devices |
        Select-Object @{N='Device'; E={ if ($_.FriendlyName) { $_.FriendlyName } else { $_.InstanceId } }}, Class, Status |
        Format-Table -AutoSize | Out-Host
    Write-Success "Present devices detected: $($devices.Count)"
    Write-Host ""
}

Write-Section "=== Windows Driver Updates ==="
Write-Host ""

if ($Update -and -not (Test-IsAdministrator)) {
    if (-not (Confirm-Action -Prompt "Driver installation requires Administrator privileges. Restart this script elevated?" -Yes:$Yes)) {
        Write-Success "No drivers were changed."
        exit 0
    }
    exit (Start-ElevatedDriverManager)
}

if ($ListDevices) {
    Show-DeviceInventory
}

$sourceFailures = 0

Write-Host "Checking Windows Update for driver updates..." -ForegroundColor $script:ColorMuted
$driverState = $null
$driverUpdates = @()
try {
    $driverState = Get-DriverUpdates
    if (@($driverState.Updates).Count -gt 0) {
        $driverUpdates = @(Select-LatestDriverPerDevice -Updates $driverState.Updates)
    }
}
catch {
    Write-WarningMessage "Windows Update could not search for drivers: $($_.Exception.Message)"
    $sourceFailures++
}

$dellSystem = $null
$dellCandidates = @()
try {
    $dellSystem = Get-DellSystemInfo
    if ($dellSystem) {
        Write-Host "Checking the Dell catalog for $($dellSystem.Model)..." -ForegroundColor $script:ColorMuted
        $catalog = Get-DellCatalog -SystemId $dellSystem.SystemId
        $dellCandidates = @(Get-DellCandidates -Catalog $catalog -Drivers @(Get-DellInstalledDrivers) `
                -Applications @(Get-DellInstalledApplications) -BiosVersion $dellSystem.BiosVersion -IsWindows11 $dellSystem.IsWindows11)
    }
}
catch {
    Write-WarningMessage "The Dell catalog could not be checked: $($_.Exception.Message)"
    $sourceFailures++
}

# When both sources offer the same hardware, keep only the newer offer.
$systemFirmwareId = Get-SystemFirmwareId
$driverUpdates = @(foreach ($driver in $driverUpdates) {
        $offeredVersion = if ($driver.Title -match '(\d+(\.\d+){3})\)?\s*$') { ConvertTo-DellVersion $Matches[1] } else { $null }

        $hardwareId = [string]$driver.DriverHardwareID

        # Never offer the BIOS twice: keep whichever source has the newer one.
        if ($dellSystem -and $systemFirmwareId -and $hardwareId -like "$systemFirmwareId*") {
            $dellBios = $dellCandidates | Where-Object { $_.Type -eq 'BIOS' -and $_.Status -eq 'Update' } | Select-Object -First 1
            if ($offeredVersion -and $offeredVersion.Major -eq 0) {
                # Windows Update publishes Dell BIOS 1.48.0 as firmware 0.1.48.0.
                $asBios = [Version]::new($offeredVersion.Minor, $offeredVersion.Build, $offeredVersion.Revision, 0)
                $installedBios = ConvertTo-DellVersion $dellSystem.BiosVersion
                if ($installedBios -and $asBios -le $installedBios) { continue }
                if ($dellBios) {
                    if ($asBios -le (ConvertTo-DellVersion $dellBios.Available)) { continue }
                    $dellCandidates = @($dellCandidates | Where-Object { $_ -ne $dellBios })
                }
            }
            elseif ($dellBios) { continue } # Versions cannot be compared; Dell's can.
        }

        $same = $dellCandidates | Where-Object {
            $_.Status -eq 'Update' -and $hardwareId -and
            @($_.Devices | Where-Object { $_.HardwareId -like "$hardwareId*" -or $_.DeviceId -like "$hardwareId*" }).Count -gt 0
        } | Select-Object -First 1

        if ($same) {
            $dellIsNewer = if ($offeredVersion) { (ConvertTo-DellVersion $same.Available) -ge $offeredVersion }
            else { $same.ReleaseDate -ge $driver.DriverVerDate }
            if ($dellIsNewer) { continue }
            $dellCandidates = @($dellCandidates | Where-Object { $_ -ne $same })
        }
        $driver
    })

$rows = @(
    foreach ($driver in $driverUpdates) {
        [PSCustomObject]@{ Source = 'Windows Update'; Type = 'Driver'; Component = $driver.Title; Installed = ''; Available = ''; Status = 'Update' }
    }
    foreach ($item in $dellCandidates) {
        [PSCustomObject]@{ Source = 'Dell'; Type = $item.Type; Component = $item.Name; Installed = $item.Installed; Available = $item.Available; Status = $item.Status }
    }
)

$dellUpdates = @($dellCandidates | Where-Object { $_.Status -eq 'Update' })
$notComparable = @($dellCandidates | Where-Object { $_.Status -ne 'Update' })
$updateCount = $driverUpdates.Count + $dellUpdates.Count

if ($rows.Count -gt 0) {
    $rows | Format-Table -Wrap -AutoSize | Out-Host
}
foreach ($item in $notComparable) {
    Write-Host "Not comparable (never installed automatically): $($item.Name) - $($item.Url)" -ForegroundColor $script:ColorMuted
}

if ($dellSystem) {
    Write-Host "Not checked: SSD and other component firmware from Dell." -ForegroundColor $script:ColorMuted
}
if ($dellSystem -and $dellSystem.ServiceTag -match '^[A-Z0-9]{5,7}$') {
    Write-Host "Dell's page for this computer: https://www.dell.com/support/home/product-support/servicetag/$($dellSystem.ServiceTag)/drivers" -ForegroundColor $script:ColorMuted
}

if ($updateCount -gt 0) {
    Write-WarningMessage "$updateCount update(s) are available."
}
elseif ($sourceFailures -gt 0) {
    Write-WarningMessage "No updates found, but the check was incomplete."
}
else {
    Write-Success "No driver updates are currently available."
}

# Fail when nothing could be checked: Windows Update failed and there is no working Dell source.
if ($sourceFailures -gt 0 -and -not $driverState -and ($sourceFailures -gt 1 -or -not $dellSystem)) { exit 1 }

if (-not $Update) {
    if ($updateCount -gt 0) {
        Write-Host "No changes were made. Run this script with -Update to install." -ForegroundColor $script:ColorMuted
    }
    exit 0
}
if ($updateCount -eq 0) { exit 0 }

$failures = 0
$installed = 0
$rebootRequired = $false
$firmwareStaged = $false # Only one firmware flash may be pending per restart.

foreach ($driver in $driverUpdates) {
    $isFirmware = $driver.DriverClass -eq 'Firmware'
    if (-not $isFirmware -and -not (Confirm-Action -Prompt "Install driver update '$($driver.Title)'?" -Yes:$Yes)) {
        continue
    }

    $biosState = $null
    $flashed = $false
    try {
        # Firmware gets the same safeguards as a Dell BIOS update.
        if ($isFirmware) {
            if ($firmwareStaged) {
                Write-WarningMessage "Restart first, then install: $($driver.Title)"
                continue
            }
            $biosState = Enter-BiosUpdate -Name $driver.Title
            if (-not $biosState) { continue }
        }

        if (-not $driver.EulaAccepted) {
            $driver.AcceptEula()
        }

        $collection = New-Object -ComObject Microsoft.Update.UpdateColl
        [void]$collection.Add($driver)

        Write-Host "Downloading $($driver.Title)..." -ForegroundColor $script:ColorMuted
        $downloader = $driverState.Session.CreateUpdateDownloader()
        $downloader.Updates = $collection
        $downloadResult = $downloader.Download()

        if ($downloadResult.ResultCode -notin @(2, 3)) {
            Write-ErrorMessage "Driver download failed with result code $($downloadResult.ResultCode)."
            $failures++
            continue
        }
        if ($downloadResult.ResultCode -eq 3) {
            Write-WarningMessage "Driver download completed with errors; installation will still be attempted."
        }

        Write-Host "Installing $($driver.Title)..." -ForegroundColor $script:ColorMuted
        $installer = $driverState.Session.CreateUpdateInstaller()
        $installer.Updates = $collection
        $installResult = $installer.Install()

        if ($installResult.ResultCode -in @(2, 3)) {
            if ($installResult.ResultCode -eq 3) {
                Write-WarningMessage "$($driver.Title) was installed with some errors."
            }
            else {
                Write-Success "Installed $($driver.Title)."
            }
            $installed++
            if ($isFirmware) { $flashed = $true; $firmwareStaged = $true }
        }
        else {
            Write-ErrorMessage "Driver installation finished with result code $($installResult.ResultCode)."
            $failures++
        }

        if ($installResult.RebootRequired) {
            $rebootRequired = $true
        }
    }
    catch {
        Write-ErrorMessage "Driver update failed: $($_.Exception.Message)"
        $failures++
    }
    finally {
        if (-not $flashed) { Exit-BiosUpdate $biosState }
    }
}

# BIOS goes last, so a pending firmware flash never overlaps with other installers.
foreach ($item in @($dellUpdates | Sort-Object { $_.Type -eq 'BIOS' })) {
    if ($item.Type -ne 'BIOS' -and -not (Confirm-Action -Prompt "Install $($item.Type) update '$($item.Name)' $($item.Available)?" -Yes:$Yes)) {
        continue
    }

    if ($item.Type -eq 'BIOS' -and $firmwareStaged) {
        Write-WarningMessage "Restart first, then run the script again to install: $($item.Name)"
        continue
    }

    try {
        $result = Install-DellPackage -Candidate $item
        if ($result -eq 'Skipped') { continue }

        $installed++
        if ($result -eq 'RebootRequired') {
            $rebootRequired = $true
            Write-Success "Installed $($item.Name); restart pending."
            continue
        }

        Write-Success "Installed $($item.Name)."
        if ($item.Type -eq 'Driver') {
            $deviceIds = @($item.Devices | ForEach-Object { $_.DeviceId })
            $unchanged = @(Get-DellInstalledDrivers | Where-Object { $deviceIds -contains $_.DeviceId -and (ConvertTo-DellVersion $_.Version) -lt (ConvertTo-DellVersion $item.Available) })
            if ($unchanged.Count -gt 0) {
                Write-WarningMessage "The driver version of $($unchanged[0].Name) is still $($unchanged[0].Version); a restart may be needed."
            }
        }
    }
    catch {
        Write-ErrorMessage "Dell update failed: $($_.Exception.Message)"
        $failures++
    }
}

Write-Host ""
Write-Host "Installed: $installed; Failed: $failures" -ForegroundColor $script:ColorMuted

if ($rebootRequired) {
    Write-WarningMessage "A system restart is required to finish installing drivers."
    if ($Restart -and (Confirm-Action -Prompt "Restart Windows now?" -Yes:$Yes)) {
        Restart-Computer
        exit 0
    }
    Write-Host "Restart Windows manually when convenient." -ForegroundColor $script:ColorMuted
}

if ($failures -gt 0) { exit 1 }
Write-Success "Driver update process complete."
