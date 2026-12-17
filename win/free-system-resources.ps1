<#
.SYNOPSIS
    Explica que consume RAM/CPU y, con opt-in, libera recursos hasta el proximo reinicio.
.DESCRIPTION
    Sin parametros es de solo lectura: resume memoria/CPU, agrupa procesos por aplicacion,
    desglosa svchost, clasifica cada consumidor y lista las apps de arranque.
    -Free ofrece detener servicios/procesos del fabricante (Razer, Alienware, Dell) y,
    uno a uno, apps de usuario pesadas. No cambia el tipo de inicio de ningun servicio:
    todo vuelve tras reiniciar. -Yes confirma sin preguntar solo lo del fabricante;
    nunca cierra apps de usuario sin confirmacion.
.PARAMETER Free
    Ofrece acciones de liberacion (pide elevacion de administrador).
.PARAMETER Yes
    Con -Free, detiene servicios/procesos del fabricante sin preguntar.
.PARAMETER Top
    Filas de los informes (por defecto 15).
#>

[CmdletBinding()]
param(
    [switch]$Free,
    [switch]$Yes,
    [ValidateRange(1, 200)][int]$Top = 15
)

. "$PSScriptRoot\lib\common.ps1"
Initialize-ScriptEnvironment -Clear

if ($Yes -and -not $Free) {
    Write-ErrorMessage "-Yes solo se puede usar junto con -Free."
    exit 2
}

if ($env:OS -ne 'Windows_NT') {
    Write-ErrorMessage "Este script solo funciona en Windows."
    exit 1
}

function Start-ElevatedResourceFreer {
    $powerShellPath = (Get-Process -Id $PID).Path
    $scriptArguments = "-Free -Top $Top"
    if ($Yes) { $scriptArguments += ' -Yes' }

    # La ventana elevada se cierra al terminar: se mantiene abierta para ver el resultado.
    $escapedPath = $PSCommandPath -replace "'", "''"
    $command = "& '$escapedPath' $scriptArguments; `$code = `$LASTEXITCODE; Read-Host 'Pulsa Enter para cerrar esta ventana'; exit `$code"
    $arguments = @('-NoProfile', '-Command', ('"{0}"' -f ($command -replace '"', '\"')))

    try {
        $process = Start-Process -FilePath $powerShellPath -ArgumentList $arguments -Verb RunAs -Wait -PassThru -ErrorAction Stop
        return $process.ExitCode
    }
    catch {
        Write-ErrorMessage "La elevacion a administrador fallo o se cancelo: $($_.Exception.Message)"
        return 1
    }
}

# Orden importa: la primera regla que coincide gana.
$script:Rules = @(
    @{ Pattern = '^(razer|rz)'; Category = 'Fabricante'; Why = 'Razer Synapse/Central: iluminacion y perifericos. Suele consumir CPU en segundo plano.' },
    @{ Pattern = '^(awcc|alienfx|alienware)'; Category = 'Fabricante'; Why = 'Alienware Command Center: control de ventiladores/iluminacion. Es prescindible.' },
    @{ Pattern = '^(supportassist|dell)'; Category = 'Fabricante'; Why = 'Dell SupportAssist/TechHub: diagnostico y actualizaciones del fabricante.' },
    @{ Pattern = '^(ekrn|egui|eset|msmpeng|nissrv|securityhealth|smartscreen)'; Category = 'Seguridad'; Why = 'Antivirus/proteccion en tiempo real. No se toca.' },
    @{ Pattern = '^(nvdisplay\.container|nvcontainer|nvidia|audiodg|rtkaud|realtek)'; Category = 'Driver'; Why = 'Controlador de GPU/audio. No se toca.' },
    @{ Pattern = '^(system|idle|registry|memcompression|smss|csrss|wininit|winlogon|services|lsass|lsaiso|fontdrvhost|dwm|svchost|sihost|ctfmon|explorer|runtimebroker|searchhost|searchindexer|startmenuexperiencehost|shellexperiencehost|taskhostw|wmiprvse|dllhost|conhost|spoolsv|textinputhost|securityhealthservice|textinputhost)'; Category = 'Sistema'; Why = 'Componente de Windows necesario.' },
    @{ Pattern = '^(code|cursor|node|npm|pnpm|git|docker|dockerd|com\.docker|wsl|wslhost|vmmem|java|python|pwsh|powershell|windowsterminal|openconsole)'; Category = 'Desarrollo'; Why = 'Herramientas de desarrollo; el uso depende de los proyectos abiertos.' },
    @{ Pattern = '^msedgewebview2'; Category = 'Aplicacion'; Why = 'Runtime web (WebView2) que usan apps como Teams, Widgets u Office; hay varios procesos.' },
    @{ Pattern = '^(msedge|chrome|firefox|brave|opera)'; Category = 'Aplicacion'; Why = 'Navegador: un proceso por pestana/extension.' }
)

function Get-ProcessClass {
    param([string]$Name)
    foreach ($rule in $script:Rules) {
        if ($Name -match $rule.Pattern) { return $rule }
    }
    return @{ Category = 'Desconocido'; Why = 'Aplicacion sin clasificar; revisa si la usas.' }
}

function Get-MemoryState {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $totalKb = [double]$os.TotalVisibleMemorySize
    $freeKb = [double]$os.FreePhysicalMemory
    $standbyMb = $null
    try {
        $mem = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfOS_Memory -ErrorAction Stop
        $standbyMb = [math]::Round((([double]$mem.StandbyCacheNormalPriorityBytes + [double]$mem.StandbyCacheReserveBytes + [double]$mem.StandbyCacheCoreBytes) / 1MB), 0)
    }
    catch { $standbyMb = $null }
    $cpuTotal = $null
    try {
        $cpu = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -ErrorAction Stop
        $cpuTotal = [int]$cpu.PercentProcessorTime
    }
    catch { $cpuTotal = $null }

    return [PSCustomObject]@{
        TotalGB   = [math]::Round($totalKb / 1MB, 1)
        FreeGB    = [math]::Round($freeKb / 1MB, 1)
        UsedPct   = [math]::Round((1 - $freeKb / $totalKb) * 100, 0)
        CommitGB  = [math]::Round((([double]$os.TotalVirtualMemorySize - [double]$os.FreeVirtualMemory) / 1MB), 1)
        CommitMaxGB = [math]::Round(([double]$os.TotalVirtualMemorySize / 1MB), 1)
        StandbyMB = $standbyMb
        CpuPct    = $cpuTotal
        Uptime    = (Get-Date) - $os.LastBootUpTime
    }
}

# Muestra dos veces TotalProcessorTime para estimar % CPU por aplicacion.
function Get-AppGroups {
    $cores = [Environment]::ProcessorCount
    $first = @{}
    foreach ($p in Get-Process -ErrorAction SilentlyContinue) {
        try { $first[$p.Id] = $p.TotalProcessorTime.TotalSeconds } catch { $null = $_ }
    }
    $started = Get-Date
    Start-Sleep -Seconds 2
    $elapsed = ((Get-Date) - $started).TotalSeconds
    $processes = @(Get-Process -ErrorAction SilentlyContinue)

    $rows = foreach ($p in $processes) {
        $delta = 0.0
        try {
            if ($first.ContainsKey($p.Id)) { $delta = $p.TotalProcessorTime.TotalSeconds - $first[$p.Id] }
        }
        catch { $delta = 0.0 }
        [PSCustomObject]@{ Name = $p.ProcessName; Id = $p.Id; WsMB = $p.WorkingSet64 / 1MB; Cpu = ($delta / ($elapsed * $cores)) * 100 }
    }

    $groups = foreach ($g in ($rows | Group-Object Name)) {
        $class = Get-ProcessClass -Name $g.Name
        [PSCustomObject]@{
            Name     = $g.Name
            Count    = $g.Count
            RamMB    = [math]::Round(($g.Group | Measure-Object WsMB -Sum).Sum, 0)
            CpuPct   = [math]::Round(($g.Group | Measure-Object Cpu -Sum).Sum, 1)
            Category = $class.Category
            Why      = $class.Why
            Ids      = @($g.Group | ForEach-Object { $_.Id })
        }
    }
    return @($groups | Sort-Object RamMB -Descending)
}

function Show-Summary {
    param($State)
    Write-Section "--- Memoria y CPU ---"
    Write-Host ("RAM: {0} GB libres de {1} GB ({2}% en uso)" -f $State.FreeGB, $State.TotalGB, $State.UsedPct)
    Write-Host ("Commit: {0} GB de {1} GB" -f $State.CommitGB, $State.CommitMaxGB)
    if ($null -ne $State.StandbyMB) {
        Write-Host ("Cache en espera (standby): {0} MB - Windows la libera sola si hace falta" -f $State.StandbyMB)
    }
    if ($null -ne $State.CpuPct) { Write-Host ("CPU total ahora: {0}%" -f $State.CpuPct) }
    Write-Host ("Encendido desde hace: {0}d {1}h {2}m" -f $State.Uptime.Days, $State.Uptime.Hours, $State.Uptime.Minutes)
    Write-Host ""
}

function Show-AppReport {
    param($Groups)
    Write-Section "--- Consumo por aplicacion (top $Top por RAM) ---"
    $Groups | Select-Object -First $Top |
        Select-Object @{N = 'App'; E = { $_.Name } }, @{N = 'Proc'; E = { $_.Count } }, @{N = 'RAM(MB)'; E = { $_.RamMB } }, @{N = 'CPU%'; E = { $_.CpuPct } }, Category |
        Format-Table -AutoSize | Out-Host

    Write-Section "--- Que es cada cosa ---"
    foreach ($g in ($Groups | Select-Object -First $Top | Where-Object { $_.Category -ne 'Sistema' -or $_.Name -eq 'svchost' })) {
        Write-Host ("{0} [{1}]: {2}" -f $g.Name, $g.Category, $g.Why)
    }
    Write-Host ""
}

function Show-SvchostBreakdown {
    Write-Section "--- svchost desglosado ---"
    try {
        $services = @(Get-CimInstance -ClassName Win32_Service -Filter "State='Running'" -ErrorAction Stop |
            Where-Object { $_.ProcessId -gt 0 -and $_.PathName -match 'svchost' })
    }
    catch {
        Write-WarningMessage "No se pudo consultar Win32_Service: $($_.Exception.Message)"
        return
    }

    $rows = foreach ($group in ($services | Group-Object ProcessId)) {
        $proc = Get-Process -Id ([int]$group.Name) -ErrorAction SilentlyContinue
        if (-not $proc) { continue }
        $names = ($group.Group | ForEach-Object { $_.Name }) -join ', '
        if ($names.Length -gt 70) { $names = $names.Substring(0, 67) + '...' }
        [PSCustomObject]@{ PID = $proc.Id; 'RAM(MB)' = [math]::Round($proc.WorkingSet64 / 1MB, 0); Servicios = $names }
    }
    @($rows | Sort-Object 'RAM(MB)' -Descending | Select-Object -First ([math]::Min($Top, 8))) |
        Format-Table -AutoSize | Out-Host
}

function Show-StartupApps {
    Write-Section "--- Apps de arranque (solo lectura) ---"
    $entries = [System.Collections.Generic.List[object]]::new()
    try {
        foreach ($s in Get-CimInstance -ClassName Win32_StartupCommand -ErrorAction Stop) {
            $entries.Add([PSCustomObject]@{ Nombre = $s.Name; Origen = $s.Location; Comando = $s.Command })
        }
    }
    catch { $null = $_ }
    foreach ($key in 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run') {
        $item = Get-ItemProperty -Path $key -ErrorAction SilentlyContinue
        if (-not $item) { continue }
        foreach ($prop in $item.PSObject.Properties) {
            if ($prop.Name -like 'PS*') { continue }
            if (-not ($entries | Where-Object { $_.Nombre -eq $prop.Name })) {
                $entries.Add([PSCustomObject]@{ Nombre = $prop.Name; Origen = $key; Comando = [string]$prop.Value })
            }
        }
    }
    if ($entries.Count -eq 0) {
        Write-Host "No se encontraron apps de arranque." -ForegroundColor $script:ColorMuted
    }
    else {
        $entries | Select-Object Nombre, @{N = 'Comando'; E = { if ($_.Comando.Length -gt 60) { $_.Comando.Substring(0, 57) + '...' } else { $_.Comando } } } |
            Format-Table -AutoSize | Out-Host
    }
}

function Show-Conclusion {
    param($Groups, $State)
    Write-Section "--- Conclusion ---"
    $vendor = @($Groups | Where-Object { $_.Category -eq 'Fabricante' })
    $vendorMb = ($vendor | Measure-Object RamMB -Sum).Sum
    $vendorCpu = ($vendor | Measure-Object CpuPct -Sum).Sum
    $top = $Groups | Where-Object { $_.Category -notin 'Sistema', 'Seguridad', 'Driver' } | Select-Object -First 1
    Write-Host ("- RAM en uso: {0}% ({1} GB libres de {2} GB)." -f $State.UsedPct, $State.FreeGB, $State.TotalGB)
    if ($top) { Write-Host ("- Mayor consumidor de usuario: {0} ({1} MB en {2} procesos)." -f $top.Name, $top.RamMB, $top.Count) }
    if ($vendor.Count -gt 0) {
        Write-Host ("- Software del fabricante: {0} MB y {1}% de CPU. Es prescindible: usa -Free para detenerlo hasta el reinicio." -f [int]$vendorMb, [math]::Round($vendorCpu, 1))
    }
    else {
        Write-Host "- No hay software del fabricante en ejecucion."
    }
    Write-Host "- La RAM 'ocupada' incluye cache que Windows libera sola; 'vaciar la RAM' no ayuda."
    Write-Host ""
}

function Get-AncestorProcessIds {
    $ids = [System.Collections.Generic.HashSet[int]]::new()
    $current = $PID
    for ($depth = 0; $depth -lt 32 -and $current -gt 0 -and $ids.Add($current); $depth++) {
        $cim = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId=$current" -ErrorAction SilentlyContinue
        if (-not $cim) { break }
        $current = [int]$cim.ParentProcessId
    }
    return $ids
}

function Invoke-FreeResources {
    param($Groups)

    $ancestorIds = Get-AncestorProcessIds
    $protectedNames = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $ancestorIds.Contains($_.Id) } |
        Select-Object -ExpandProperty ProcessName -Unique)
    if ($protectedNames.Count -gt 0) {
        Write-Host ("No se cerrara: {0} (aloja este script)." -f ($protectedNames -join ', ')) -ForegroundColor $script:ColorMuted
    }

    # 1) Servicios del fabricante
    Write-Section "--- Servicios del fabricante ---"
    $patterns = 'Razer*', 'RzKL*', 'AWCC*', 'Alienware*', 'AlienFX*', 'SupportAssist*', 'Dell*TechHub*', 'DellClientManagement*'
    $services = @(Get-Service -ErrorAction SilentlyContinue | Where-Object {
            $svc = $_
            $svc.Status -eq 'Running' -and ($patterns | Where-Object { $svc.Name -like $_ -or $svc.DisplayName -like $_ })
        })
    if ($services.Count -eq 0) {
        Write-Host "Ningun servicio del fabricante en ejecucion." -ForegroundColor $script:ColorMuted
    }
    else {
        $services | ForEach-Object { Write-Host ("  {0} ({1})" -f $_.DisplayName, $_.Name) }
        if (Confirm-Action -Prompt "Detener estos $($services.Count) servicios hasta el proximo reinicio?" -Yes:$Yes) {
            foreach ($svc in $services) {
                try {
                    Stop-Service -Name $svc.Name -Force -ErrorAction Stop
                    Write-Success "Detenido: $($svc.Name)"
                }
                catch { Write-WarningMessage "No se pudo detener $($svc.Name): $($_.Exception.Message)" }
            }
        }
    }
    Write-Host ""

    # 2) Procesos del fabricante restantes
    Write-Section "--- Procesos del fabricante ---"
    $vendorProcs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
            (Get-ProcessClass -Name $_.ProcessName).Category -eq 'Fabricante' -and
            -not $ancestorIds.Contains($_.Id) -and $_.ProcessName -notin $protectedNames
        })
    if ($vendorProcs.Count -eq 0) {
        Write-Host "Ningun proceso del fabricante en ejecucion." -ForegroundColor $script:ColorMuted
    }
    else {
        $vendorProcs | Group-Object ProcessName | ForEach-Object { Write-Host ("  {0} ({1} procesos)" -f $_.Name, $_.Count) }
        if (Confirm-Action -Prompt "Cerrar estos $($vendorProcs.Count) procesos?" -Yes:$Yes) {
            foreach ($proc in $vendorProcs) {
                try { Stop-Process -Id $proc.Id -Force -ErrorAction Stop }
                catch { Write-WarningMessage "No se pudo cerrar $($proc.ProcessName) ($($proc.Id)): $($_.Exception.Message)" }
            }
            Write-Success "Procesos del fabricante cerrados."
        }
    }
    Write-Host ""

    # 3) Apps de usuario pesadas: siempre una a una, nunca con -Yes
    Write-Section "--- Apps de usuario pesadas ---"
    $heavy = @($Groups | Where-Object {
            $_.Category -in 'Desarrollo', 'Aplicacion', 'Desconocido' -and $_.RamMB -ge 300 -and $_.Name -notin $protectedNames
        } | Select-Object -First $Top)
    if ($heavy.Count -eq 0) {
        Write-Host "Ninguna app de usuario supera 300 MB." -ForegroundColor $script:ColorMuted
    }
    foreach ($app in $heavy) {
        $prompt = "Cerrar {0} ({1} procesos, {2} MB)? Se puede perder trabajo sin guardar." -f $app.Name, $app.Count, $app.RamMB
        if (-not (Confirm-Action -Prompt $prompt)) { continue }
        $running = @(Get-Process -Name $app.Name -ErrorAction SilentlyContinue)
        foreach ($proc in $running) {
            try { $null = $proc.CloseMainWindow() } catch { $null = $_ }
        }
        Start-Sleep -Seconds 3
        foreach ($proc in @(Get-Process -Name $app.Name -ErrorAction SilentlyContinue)) {
            try { Stop-Process -Id $proc.Id -Force -ErrorAction Stop }
            catch { Write-WarningMessage "No se pudo cerrar $($proc.ProcessName) ($($proc.Id)): $($_.Exception.Message)" }
        }
        Write-Success "Cerrado: $($app.Name)"
    }
    Write-Host ""
}

# --- Flujo principal ---
if ($Free -and -not (Test-IsAdministrator)) {
    Write-WarningMessage "-Free necesita administrador para detener servicios. Solicitando elevacion..."
    exit (Start-ElevatedResourceFreer)
}

$before = Get-MemoryState
Show-Summary -State $before
$groups = Get-AppGroups
Show-AppReport -Groups $groups
Show-SvchostBreakdown
Show-StartupApps
Show-Conclusion -Groups $groups -State $before

if (-not $Free) {
    Write-Host "Modo diagnostico: no se cambio nada. Usa -Free para liberar recursos hasta el reinicio." -ForegroundColor $script:ColorMuted
    exit 0
}

Invoke-FreeResources -Groups $groups
Start-Sleep -Seconds 2
$after = Get-MemoryState
Write-Section "--- Antes -> Despues ---"
Write-Host ("RAM libre: {0} GB -> {1} GB ({2:+0.0;-0.0;0.0} GB)" -f $before.FreeGB, $after.FreeGB, ($after.FreeGB - $before.FreeGB))
Write-Host ("RAM en uso: {0}% -> {1}%" -f $before.UsedPct, $after.UsedPct)
Write-Host "Los cambios duran hasta el proximo reinicio; no se modifico ningun tipo de inicio." -ForegroundColor $script:ColorMuted
exit 0
