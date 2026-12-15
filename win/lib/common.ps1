Set-StrictMode -Version 2.0

$script:ColorPrimary = "Cyan"
$script:ColorSuccess = "Green"
$script:ColorWarning = "Yellow"
$script:ColorError = "Red"
$script:ColorMuted = "DarkGray"

# Exit status meaning "an update is available" (same value as EXIT_UPDATE_AVAILABLE in mac/lib/common.zsh).
$script:ExitUpdateAvailable = 10

function Initialize-ScriptEnvironment {
    [CmdletBinding()]
    param([switch]$Clear)

    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    # A script launched by another script (AUTO_SCRIPTS_NESTED=1) must not wipe the caller's output.
    if ($Clear -and -not $env:AUTO_SCRIPTS_NESTED -and $Host.Name -eq "ConsoleHost" -and -not [Console]::IsOutputRedirected) {
        Clear-Host
    }
}

function Write-Section {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)
    Write-Host $Message -ForegroundColor $script:ColorPrimary
}

function Write-Success {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)
    Write-Host $Message -ForegroundColor $script:ColorSuccess
}

function Write-WarningMessage {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)
    Write-Warning $Message
}

function Write-ErrorMessage {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)
    Write-Host $Message -ForegroundColor $script:ColorError
}

function Test-CommandAvailable {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)
    return $null -ne (Get-Command $Name -ErrorAction SilentlyContinue)
}

function Test-IsAdministrator {
    [CmdletBinding()]
    param()

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Confirm-Action {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [switch]$Yes
    )

    if ($Yes) {
        return $true
    }

    if ([Console]::IsInputRedirected) {
        return $false
    }

    $answer = Read-Host "$Prompt [y/N]"
    return $answer -match '^(?i:y|yes)$'
}

function ConvertTo-VersionNumber {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Version)

    $normalized = $Version.Trim() -replace '^v', ''
    if ($normalized -notmatch '^\d+\.\d+\.\d+$') {
        throw "Invalid semantic version: $Version"
    }
    return [Version]$normalized
}

function Get-RemoteJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][uri]$Uri,
        [int]$TimeoutSec = 20
    )

    return (Invoke-RestMethod -Uri $Uri -TimeoutSec $TimeoutSec -ErrorAction Stop)
}

# True when $Path is $Root or lives inside it (separator-aware: C:\x\pnpm2 is NOT inside C:\x\pnpm).
function Test-PathUnder {
    [CmdletBinding()]
    param(
        [string]$Path,
        [string]$Root
    )

    if (-not $Path -or -not $Root) { return $false }
    try {
        $fullPath = [IO.Path]::GetFullPath($Path).TrimEnd('\')
        $fullRoot = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    }
    catch { return $false }

    return ($fullPath -ieq $fullRoot) -or $fullPath.StartsWith($fullRoot + '\', [StringComparison]::OrdinalIgnoreCase)
}

# Runs a native command capturing stdout, stderr and exit code separately.
# Usage: $r = Invoke-NativeCapture npm @('list','--global','--json')
function Invoke-NativeCapture {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Command,
        [string[]]$Arguments = @()
    )

    $errorFile = [IO.Path]::GetTempFileName()
    try {
        $output = (& $Command @Arguments 2>$errorFile | Out-String).Trim()
        $exitCode = $LASTEXITCODE
        $errorText = (Get-Content -LiteralPath $errorFile -Raw -ErrorAction SilentlyContinue | Out-String).Trim()
        return [PSCustomObject]@{ Output = $output; Error = $errorText; ExitCode = $exitCode }
    }
    finally {
        Remove-Item -LiteralPath $errorFile -Force -ErrorAction SilentlyContinue
    }
}

function Get-CommandPath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)

    $command = Get-Command $Name -ErrorAction SilentlyContinue
    if (-not $command) {
        return $null
    }

    $pathProperty = $command.PSObject.Properties['Path']
    if ($pathProperty -and $pathProperty.Value) {
        return [string]$pathProperty.Value
    }

    $sourceProperty = $command.PSObject.Properties['Source']
    if ($sourceProperty) {
        return [string]$sourceProperty.Value
    }
    return $null
}
