# Dell / Alienware update catalog support. Requires lib\common.ps1.

$script:DellDownloadRoot = 'https://downloads.dell.com/'
$script:DellNamespace = 'openmanage/cm/dm'

# Dell numbers application packages independently of what Windows registers, so only the
# applications listed here are compared. Registry/Appx name the installed product.
$script:DellApplicationMap = @(
    @{ Package = 'Alienware Command Center*'; Registry = @('Alienware Command Center Package Manager'); Appx = @(); Comparable = $true }
    @{ Package = '*Update Windows Universal*'; Registry = @('Alienware Update for Windows Universal', 'Dell Update for Windows Universal', 'Dell Command | Update for Windows Universal'); Appx = @('DellInc.AlienwareUpdate', 'DellInc.DellUpdate', 'DellInc.DellCommandUpdate'); Comparable = $true }
    @{ Package = '*SupportAssist OS Recovery Plugin*'; Registry = @('*SupportAssist OS Recovery Plugin*'); Appx = @(); Comparable = $true }
    @{ Package = '*Thunderbolt Controller Application*'; Registry = @(); Appx = @('AppUp.ThunderboltControlCenter'); Comparable = $true }
    @{ Package = '*Realtek Audio Console*'; Registry = @(); Appx = @('RealtekSemiconductorCorp.RealtekAudioControl'); Comparable = $false }
)

# Four-part version, or $null when the text is not a numeric version.
function ConvertTo-DellVersion {
    param([string]$Text)

    if (-not $Text -or $Text.Trim() -notmatch '^\d+(\.\d+){1,3}$') { return $null }
    $parts = @($Text.Trim().Split('.'))
    while ($parts.Count -lt 4) { $parts += '0' }
    try { return [Version]($parts -join '.') }
    catch { return $null }
}

function Get-DellSystemInfo {
    $computer = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
    if ($computer.Manufacturer -notmatch 'Dell|Alienware') { return $null }

    $bios = Get-CimInstance Win32_BIOS -ErrorAction Stop
    return [PSCustomObject]@{
        Model       = [string]$computer.Model
        SystemId    = [string]$computer.SystemSKUNumber
        BiosVersion = [string]$bios.SMBIOSBIOSVersion
        ServiceTag  = [string]$bios.SerialNumber
        IsWindows11 = [Environment]::OSVersion.Version.Build -ge 22000
    }
}

function Test-DellSignature {
    param([Parameter(Mandatory)][string]$Path)

    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne 'Valid' -or -not $signature.SignerCertificate) { return $false }
    return $signature.SignerCertificate.Subject -match '(^|, )O="?Dell( Technologies)? Inc\.?"?(,|$)'
}

# Creates a directory whose permissions are in place from the first instant.
function New-RestrictedDirectory {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Sddl
    )

    $security = New-Object System.Security.AccessControl.DirectorySecurity
    $security.SetSecurityDescriptorSddlForm($Sddl)
    if ($PSVersionTable.PSEdition -eq 'Core') {
        [System.IO.FileSystemAclExtensions]::Create([System.IO.DirectoryInfo]::new($Path), $security)
    }
    else { [void][System.IO.Directory]::CreateDirectory($Path, $security) }
}

# A new empty directory. When elevated it lives under the Windows temp folder, writable only by
# Administrators and SYSTEM: inside the user's own %TEMP% a non-elevated process could rename
# the whole directory and put its own file where the verified one was.
function New-DellWorkDirectory {
    $name = 'auto-scripts-dell-' + [Guid]::NewGuid().ToString('N')

    if (Test-IsAdministrator) {
        $path = Join-Path $env:SystemRoot "Temp\$name"
        New-RestrictedDirectory -Path $path -Sddl 'O:BAD:P(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)'
    }
    else {
        $path = Join-Path ([IO.Path]::GetTempPath()) $name
        [void](New-Item -ItemType Directory -Path $path -ErrorAction Stop)
    }
    return $path
}

function Save-DellFile {
    param(
        [Parameter(Mandatory)][string]$RelativePath,
        [Parameter(Mandatory)][string]$Destination,
        [string]$Sha256
    )

    if ($RelativePath -notmatch '^[\w\-./]+$' -or $RelativePath -match '\.\.') {
        throw "Unexpected path in the Dell catalog: $RelativePath"
    }

    $previousProgress = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    try {
        Invoke-WebRequest -Uri ($script:DellDownloadRoot + $RelativePath.TrimStart('/')) -OutFile $Destination -UseBasicParsing -TimeoutSec 1800 -ErrorAction Stop
    }
    finally { $ProgressPreference = $previousProgress }

    if ($Sha256 -and (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash -ine $Sha256) {
        throw "Hash mismatch for $RelativePath; the file was discarded."
    }
    if (-not (Test-DellSignature -Path $Destination)) {
        throw "$RelativePath does not carry a valid Dell signature; the file was discarded."
    }
}

# Extracts the single XML document that a Dell catalog cabinet contains.
function Read-DellCab {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Destination
    )

    [void](New-Item -ItemType Directory -Path $Destination -ErrorAction Stop)
    $expand = Join-Path $env:SystemRoot 'System32\expand.exe'
    $result = Invoke-NativeCapture $expand @($Path, '-F:*', $Destination)
    $files = @(Get-ChildItem -LiteralPath $Destination -File)
    if ($result.ExitCode -ne 0 -or $files.Count -ne 1) {
        throw "Could not extract the Dell catalog: $($result.Output)"
    }

    $document = New-Object System.Xml.XmlDocument
    $document.XmlResolver = $null
    $document.Load($files[0].FullName)
    return $document
}

function New-DellNamespaceManager {
    param([Parameter(Mandatory)][System.Xml.XmlDocument]$Document)

    $manager = New-Object System.Xml.XmlNamespaceManager($Document.NameTable)
    $manager.AddNamespace('d', $script:DellNamespace)
    return , $manager
}

function Get-DellCatalog {
    param([Parameter(Mandatory)][string]$SystemId)

    if ($SystemId -notmatch '^[0-9A-Fa-f]{4}$') {
        throw "Unexpected Dell system ID: '$SystemId'"
    }

    $directory = New-DellWorkDirectory
    try {
        $indexCab = Join-Path $directory 'index.cab'
        Save-DellFile -RelativePath 'catalog/CatalogIndexPC.cab' -Destination $indexCab
        $index = Read-DellCab -Path $indexCab -Destination (Join-Path $directory 'index')

        $xpath = "//d:GroupManifest[d:SupportedSystems/d:Brand/d:Model[@systemID='$($SystemId.ToUpperInvariant())']]/d:ManifestInformation"
        $manifest = $index.SelectSingleNode($xpath, (New-DellNamespaceManager $index))
        if (-not $manifest) { throw "Dell publishes no catalog for system ID $SystemId." }

        $hash = $manifest.SelectSingleNode("d:Cryptography/d:Hash[@algorithm='SHA256']", (New-DellNamespaceManager $index))
        if (-not $hash) { throw "The Dell catalog index has no SHA256 hash for system ID $SystemId." }

        $modelCab = Join-Path $directory 'model.cab'
        Save-DellFile -RelativePath $manifest.GetAttribute('path') -Destination $modelCab -Sha256 $hash.InnerText.Trim()
        return Read-DellCab -Path $modelCab -Destination (Join-Path $directory 'model')
    }
    finally {
        Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Get-DellInstalledDrivers {
    Get-CimInstance Win32_PnPSignedDriver -ErrorAction Stop |
        Where-Object { $_.DeviceID -and $_.DriverVersion } |
        ForEach-Object {
            [PSCustomObject]@{
                Name       = [string]$_.DeviceName
                DeviceId   = [string]$_.DeviceID
                HardwareId = [string]$_.HardWareID
                Version    = [string]$_.DriverVersion
            }
        }
}

function Get-DellInstalledApplications {
    $roots = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
             'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    foreach ($entry in (Get-ItemProperty $roots -ErrorAction SilentlyContinue)) {
        $name = $entry.PSObject.Properties['DisplayName']
        $version = $entry.PSObject.Properties['DisplayVersion']
        if ($name -and $version) {
            [PSCustomObject]@{ Kind = 'Registry'; Name = [string]$name.Value; Version = [string]$version.Value }
        }
    }

    try {
        foreach ($package in (Get-AppxPackage -ErrorAction Stop)) {
            [PSCustomObject]@{ Kind = 'Appx'; Name = [string]$package.Name; Version = [string]$package.Version }
        }
    }
    catch {
        Write-WarningMessage "Store applications could not be listed: $($_.Exception.Message)"
    }
}

# Lookup keys for an installed device, comparable with the keys of a catalog device entry.
function Get-DellDeviceKeys {
    param([Parameter(Mandatory)]$Device)

    $id = $Device.HardwareId
    if ($id -match 'VEN_([0-9A-F]{4})&DEV_([0-9A-F]{4})') {
        $vendor = $Matches[1]
        $model = $Matches[2]
        "PCI:$vendor/$model".ToUpperInvariant()
        if ($id -match 'SUBSYS_([0-9A-F]{4})([0-9A-F]{4})') {
            # PCI writes SUBSYS_<device><vendor>; HD Audio buses write SUBSYS_<vendor><device>.
            # -like keeps $Matches intact; a second -match would overwrite the captures.
            if ($id -like 'PCI\*') { $subDevice = $Matches[1]; $subVendor = $Matches[2] }
            else { $subVendor = $Matches[1]; $subDevice = $Matches[2] }
            "PCI:$vendor/$model/$subDevice/$subVendor".ToUpperInvariant()
        }
    }
    if ($id) { "ID:$id".ToUpperInvariant() }
    # The device instance ID without its instance suffix (for example ACPI\INTC1051).
    "ID:$($Device.DeviceId -replace '\\[^\\]*$', '')".ToUpperInvariant()
}

function New-DellResult {
    param($Type, $Name, $Installed, $Available, $Status, $Component, $Devices = @())

    return [PSCustomObject]@{
        Source      = 'Dell'
        Type        = $Type
        Name        = $Name
        Installed   = $Installed
        Available   = $Available
        Status      = $Status
        Path        = $Component.Path
        Sha256      = $Component.Sha256
        ReleaseDate = $Component.Date
        Url         = $Component.Url
        Devices     = @($Devices)
    }
}

# Pure comparison of a model catalog with what is installed. Returns only items that are newer
# than the installed version ('Update') or that cannot be compared safely ('NotComparable').
function Get-DellCandidates {
    param(
        [Parameter(Mandatory)][System.Xml.XmlDocument]$Catalog,
        [object[]]$Drivers = @(),
        [object[]]$Applications = @(),
        [string]$BiosVersion,
        [bool]$IsWindows11 = $true
    )

    $ns = New-DellNamespaceManager $Catalog
    $osPrefix = if ($IsWindows11) { 'W21' } else { 'W10' }

    $deviceIndex = @{}
    foreach ($driver in $Drivers) {
        foreach ($key in @(Get-DellDeviceKeys $driver | Select-Object -Unique)) {
            if (-not $deviceIndex.ContainsKey($key)) { $deviceIndex[$key] = [System.Collections.Generic.List[object]]::new() }
            $deviceIndex[$key].Add($driver)
        }
    }

    $best = @{}
    $legacy = @{}
    $bios = $null
    $apps = @{}

    foreach ($node in $Catalog.SelectNodes('//d:SoftwareComponent', $ns)) {
        $typeNode = $node.SelectSingleNode('d:ComponentType', $ns)
        if (-not $typeNode) { continue }
        $type = $typeNode.GetAttribute('value')
        if ($type -notin @('DRVR', 'BIOS', 'APAC')) { continue }

        $osNodes = @($node.SelectNodes('d:SupportedOperatingSystems/d:OperatingSystem', $ns))
        if ($osNodes.Count -gt 0 -and -not ($osNodes | Where-Object { $_.GetAttribute('osCode') -like "$osPrefix*" })) { continue }

        $hashNode = $node.SelectSingleNode("d:Cryptography/d:Hash[@algorithm='SHA256']", $ns)
        $urlNode = $node.SelectSingleNode('d:ImportantInfo', $ns)
        $date = [datetime]::MinValue
        [void][datetime]::TryParse($node.GetAttribute('dateTime'), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$date)
        $component = [PSCustomObject]@{
            Name    = $node.SelectSingleNode('d:Name/d:Display', $ns).InnerText.Trim()
            Version = $node.GetAttribute('vendorVersion')
            Path    = $node.GetAttribute('path')
            Sha256  = if ($hashNode) { $hashNode.InnerText.Trim() } else { $null }
            Date    = $date
            Url     = if ($urlNode) { $urlNode.GetAttribute('URL') } else { $null }
        }

        if ($type -eq 'BIOS') {
            $version = ConvertTo-DellVersion $component.Version
            if ($version -and (-not $bios -or $version -gt $bios.Version)) {
                $bios = [PSCustomObject]@{ Version = $version; Component = $component }
            }
            continue
        }

        if ($type -eq 'APAC') {
            $map = $script:DellApplicationMap | Where-Object { $component.Name -like $_.Package } | Select-Object -First 1
            $version = ConvertTo-DellVersion $component.Version
            if (-not $map -or -not $version) { continue }
            if (-not $apps.ContainsKey($map.Package) -or $version -gt $apps[$map.Package].Version) {
                $apps[$map.Package] = [PSCustomObject]@{ Version = $version; Component = $component; Map = $map }
            }
            continue
        }

        # Drivers: DCH packages state the real driver (INF) version per hardware ID, which can
        # differ completely from the package version. Legacy packages only have the latter.
        $entries = @($node.SelectNodes("d:SupportedDCHDevices/d:Device[@infType='base']", $ns))
        $isDch = $null -ne $node.SelectSingleNode('d:SupportedDCHDevices', $ns)
        if (-not $isDch) { $entries = @($node.SelectNodes('d:SupportedDevices/d:Device', $ns)) }

        foreach ($entry in $entries) {
            $keys = @(
                foreach ($pci in $entry.SelectNodes('d:PCIInfo', $ns)) {
                    $key = "PCI:$($pci.GetAttribute('vendorID'))/$($pci.GetAttribute('deviceID'))"
                    if ($pci.GetAttribute('subDeviceID')) { $key += "/$($pci.GetAttribute('subDeviceID'))/$($pci.GetAttribute('subVendorID'))" }
                    $key.ToUpperInvariant()
                }
                foreach ($generic in $entry.SelectNodes('d:Generic', $ns)) { "ID:$($generic.InnerText.Trim())".ToUpperInvariant() }
            )

            foreach ($key in $keys) {
                if (-not $deviceIndex.ContainsKey($key)) { continue }
                foreach ($device in $deviceIndex[$key]) {
                    if (-not $isDch) {
                        $legacy[$device.DeviceId] = [PSCustomObject]@{ Device = $device; Component = $component }
                        continue
                    }
                    $version = ConvertTo-DellVersion $entry.GetAttribute('version')
                    if (-not $version) { continue }
                    $current = $best[$device.DeviceId]
                    if (-not $current -or $version -gt $current.Version -or ($version -eq $current.Version -and $date -gt $current.Component.Date)) {
                        $best[$device.DeviceId] = [PSCustomObject]@{ Version = $version; Component = $component; Device = $device }
                    }
                }
            }
        }
    }

    $outdated = @($best.Values | Where-Object {
            $installed = ConvertTo-DellVersion $_.Device.Version
            $installed -and $_.Version -gt $installed
        })
    foreach ($group in ($outdated | Group-Object { $_.Component.Path })) {
        $first = $group.Group[0]
        New-DellResult -Type 'Driver' -Name $first.Component.Name -Installed $first.Device.Version -Available ([string]$first.Version) -Status 'Update' -Component $first.Component -Devices @($group.Group | ForEach-Object { $_.Device })
    }

    $unknown = @($legacy.Keys | Where-Object { -not $best.ContainsKey($_) } | ForEach-Object { $legacy[$_] })
    foreach ($group in ($unknown | Group-Object { $_.Device.DeviceId })) {
        $first = $group.Group[0]
        New-DellResult -Type 'Driver' -Name $first.Component.Name -Installed $first.Device.Version -Available $first.Component.Version -Status 'NotComparable' -Component $first.Component -Devices @($first.Device)
    }

    foreach ($app in $apps.Values) {
        $installed = @($Applications | Where-Object {
                $application = $_
                $patterns = if ($application.Kind -eq 'Appx') { $app.Map.Appx } else { $app.Map.Registry }
                @($patterns | Where-Object { $application.Name -like $_ }).Count -gt 0
            } | ForEach-Object { ConvertTo-DellVersion $_.Version } | Where-Object { $_ } | Sort-Object -Descending)
        if ($installed.Count -eq 0) { continue } # Never add software that is not installed.

        if (-not $app.Map.Comparable) {
            New-DellResult -Type 'Application' -Name $app.Component.Name -Installed ([string]$installed[0]) -Available $app.Component.Version -Status 'NotComparable' -Component $app.Component
        }
        elseif ($app.Version -gt $installed[0]) {
            New-DellResult -Type 'Application' -Name $app.Component.Name -Installed ([string]$installed[0]) -Available $app.Component.Version -Status 'Update' -Component $app.Component
        }
    }

    if ($bios) {
        $installed = ConvertTo-DellVersion $BiosVersion
        if (-not $installed) {
            New-DellResult -Type 'BIOS' -Name $bios.Component.Name -Installed $BiosVersion -Available $bios.Component.Version -Status 'NotComparable' -Component $bios.Component
        }
        elseif ($bios.Version -gt $installed) {
            New-DellResult -Type 'BIOS' -Name $bios.Component.Name -Installed $BiosVersion -Available $bios.Component.Version -Status 'Update' -Component $bios.Component
        }
    }
}

# Hardware ID of the system firmware (BIOS) as Windows Update names it, or $null. The ESRT
# marks it with Type 1; other firmware (SSD, devices) must not be read as a BIOS version.
function Get-SystemFirmwareId {
    foreach ($entry in (Get-ChildItem 'HKLM:\HARDWARE\UEFI\ESRT' -ErrorAction SilentlyContinue)) {
        if ($entry.GetValue('Type') -eq 1) { return "UEFI\RES_$($entry.PSChildName)" }
    }
    return $null
}

# Resumes BitLocker only when this run suspended it.
function Exit-BiosUpdate {
    param($State)

    if ($State -and $State.Suspended) {
        [void](Resume-BitLocker -MountPoint $env:SystemDrive -ErrorAction SilentlyContinue)
    }
}

# Asks for the dedicated BIOS confirmation (-Yes never covers it) and prepares the machine.
# Returns $null when the firmware must not be flashed; otherwise the state for Exit-BiosUpdate.
function Enter-BiosUpdate {
    param([Parameter(Mandatory)][string]$Name)

    Add-Type -AssemblyName System.Windows.Forms
    if ([System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus -ne 'Online') {
        Write-WarningMessage "BIOS update skipped: connect the charger and run the script again."
        return $null
    }

    Write-WarningMessage "A BIOS update must not be interrupted. Save your work and keep the charger connected."
    if (-not (Confirm-Action -Prompt "Install BIOS update '$Name'?")) {
        Write-WarningMessage "BIOS update skipped (it always requires an interactive confirmation)."
        return $null
    }

    $suspended = $false
    if (Get-Command Get-BitLockerVolume -ErrorAction SilentlyContinue) {
        $volume = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop
        if ([string]$volume.ProtectionStatus -eq 'On') {
            [void](Suspend-BitLocker -MountPoint $env:SystemDrive -RebootCount 1 -ErrorAction Stop)
            $suspended = $true
            Write-WarningMessage "BitLocker is suspended until the next restart. Have your recovery key at hand."
        }
    }
    return [PSCustomObject]@{ Suspended = $suspended }
}

# Downloads, verifies and runs one Dell Update Package. Returns 'Installed', 'RebootRequired'
# or 'Skipped'; throws on failure.
function Install-DellPackage {
    param([Parameter(Mandatory)]$Candidate)

    if (-not $Candidate.Sha256) { throw "The catalog has no SHA256 hash for this package." }

    $directory = New-DellWorkDirectory
    $biosState = $null
    $flashed = $false
    try {
        $installer = Join-Path $directory (Split-Path $Candidate.Path -Leaf)
        if ([IO.Path]::GetExtension($installer) -ne '.exe') { throw "Unsupported package type: $($Candidate.Path)" }

        Write-Host "Downloading $($Candidate.Name)..." -ForegroundColor $script:ColorMuted
        Save-DellFile -RelativePath $Candidate.Path -Destination $installer -Sha256 $Candidate.Sha256

        if ($Candidate.Type -eq 'BIOS') {
            $biosState = Enter-BiosUpdate -Name "$($Candidate.Name) $($Candidate.Available)"
            if (-not $biosState) { return 'Skipped' }
        }

        $logDirectory = Join-Path $env:SystemRoot 'Logs\auto-scripts-dell'
        [void](New-Item -ItemType Directory -Path $logDirectory -Force)
        $log = Join-Path $logDirectory ((Split-Path $installer -Leaf) -replace '\.exe$', '.log')

        Write-Host "Installing $($Candidate.Name)..." -ForegroundColor $script:ColorMuted
        # Verified again because a confirmation prompt may have waited since the download.
        if ((Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash -ine $Candidate.Sha256 -or -not (Test-DellSignature -Path $installer)) {
            throw "The downloaded installer changed before it could run."
        }
        $process = Start-Process -FilePath $installer -ArgumentList '/s', "/l=`"$log`"" -WorkingDirectory $directory -Wait -PassThru -ErrorAction Stop

        # Dell Update Package exit codes: 0 success, 2 and 6 restart needed, 3 already current.
        switch ($process.ExitCode) {
            0 { $flashed = $true; return 'Installed' }
            { $_ -in 2, 6 } { $flashed = $true; return 'RebootRequired' }
            3 { Write-WarningMessage "The package reports that this version or a newer one is already installed."; return 'Skipped' }
            default { throw "Installer finished with exit code $($process.ExitCode). Log: $log" }
        }
    }
    finally {
        if (-not $flashed) { Exit-BiosUpdate $biosState }
        Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
    }
}
