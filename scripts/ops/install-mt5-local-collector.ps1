# ══════════════════════════════════════════════════════════════════
# install-mt5-local-collector.ps1 - install autostart + self-heal guard
# for the customer-local MT5 collector (D:\mt5-local-collector, :9099).
#
# Recommended mode (needs elevated Administrator PowerShell):
#   powershell -NoProfile -ExecutionPolicy Bypass -File install-mt5-local-collector.ps1
#   -> registers interactive scheduled task (AtLogOn + every 5 min, /it),
#      same session pattern as scripts/ops/register-mt5-task.ps1.
#
# Non-elevated fallback (no admin token / UAC filtered):
#   ... -UseStartupFallback
#   -> writes a hidden launcher into the user Startup folder; runs once at
#      logon and keeps a 60s in-process guard loop alive.
#
# Uninstall:
#   ... -Uninstall   (add -UseStartupFallback to remove the Startup launcher;
#                     add -RemoveDeployedScript to delete the local guard copy)
#
# Target-machine model: ship this installer AND mt5-local-collector-guard.py
# together to the target machine. The installer copies the guard into
# <InstallDir> (default: <CollectorRoot>) and registers the task/Startup
# against that LOCAL copy only - the runtime never references this toolbox or
# any build-machine path (dist self-containment rule in AGENTS.md #3).
#
# Token is NOT stored here; the guard reads it from <root>\start_collector.bat.
# NOTE: keep this file ASCII-only (Windows PowerShell 5.1 reads UTF-8 no-BOM as ANSI).
# ══════════════════════════════════════════════════════════════════
param(
    [string]$CollectorRoot = '',
    [string]$InstallDir = '',
    [string]$TaskName = 'MT5LocalCollectorGuard',
    [string]$User = 'Administrator',
    [switch]$UseStartupFallback,
    [switch]$Uninstall,
    [switch]$RemoveDeployedScript
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

if (-not $CollectorRoot) {
    $CollectorRoot = if ($env:MT5_LOCAL_COLLECTOR_ROOT) { $env:MT5_LOCAL_COLLECTOR_ROOT } else { 'D:\mt5-local-collector' }
}
$CollectorRoot = [IO.Path]::GetFullPath($CollectorRoot)
if (-not $InstallDir) { $InstallDir = $CollectorRoot }
$InstallDir = [IO.Path]::GetFullPath($InstallDir)
$Guard = Join-Path $PSScriptRoot 'mt5-local-collector-guard.py'
$DeployedGuard = Join-Path $InstallDir 'mt5-local-collector-guard.py'
$PythonW = Join-Path $CollectorRoot '.venv\Scripts\pythonw.exe'
$StartupBat = Join-Path ([Environment]::GetFolderPath('Startup')) 'mt5-collector-autostart.bat'

if ($Uninstall) {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "[OK] removed scheduled task $TaskName"
    }
    if ($UseStartupFallback -and (Test-Path $StartupBat)) {
        Remove-Item -LiteralPath $StartupBat -Force
        Write-Host "[OK] removed $StartupBat"
    }
    if (-not $UseStartupFallback -and (Test-Path $StartupBat)) {
        Write-Host "[WARN] Startup launcher still exists: $StartupBat (run -Uninstall -UseStartupFallback)"
    }
    if ($RemoveDeployedScript -and (Test-Path $DeployedGuard)) {
        Remove-Item -LiteralPath $DeployedGuard -Force
        Write-Host "[OK] removed $DeployedGuard"
    }
    exit 0
}

if (-not (Test-Path $Guard)) { throw "guard script not found: $Guard" }
if (-not (Test-Path $PythonW)) { throw "collector venv pythonw not found: $PythonW" }
if (-not (Test-Path (Join-Path $CollectorRoot 'start_collector.bat'))) {
    throw "start_collector.bat not found in $CollectorRoot"
}
# Deploy guard to target-machine local path; task/Startup never point at toolbox.
[void](New-Item -ItemType Directory -Path $InstallDir -Force)
Copy-Item -LiteralPath $Guard -Destination $DeployedGuard -Force
Write-Host "[OK] deployed guard -> $DeployedGuard"
$GuardArgs = '"{0}" --root "{1}" --loop' -f $DeployedGuard, $CollectorRoot

if ($UseStartupFallback) {
    $lines = @(
        '@echo off',
        'REM Installed by deploy/scripts/ops/install-mt5-local-collector.ps1 -UseStartupFallback',
        'REM Token and startup logic stay in <CollectorRoot>\start_collector.bat.',
        ('start "" "{0}" {1}' -f $PythonW, $GuardArgs)
    )
    [IO.File]::WriteAllText($StartupBat, (($lines -join "`r`n") + "`r`n"), [Text.Encoding]::ASCII)
    Write-Host "[OK] installed Startup launcher: $StartupBat"
    exit 0
}

# Elevated mode: interactive scheduled task (AtLogOn + every 5 min).
$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existing) {
    if ($existing.Principal.LogonType -notin @('Interactive', 'InteractiveToken')) {
        throw "existing task $TaskName is not interactive (would land in Session 0); remove it first"
    }
    $xml = Export-ScheduledTask -TaskName $TaskName
    $doc = [xml]$xml
    $ns = New-Object Xml.XmlNamespaceManager($doc.NameTable)
    $ns.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')
    $exec = $doc.SelectSingleNode('/t:Task/t:Actions/t:Exec', $ns)
    if (-not $exec) { throw "task $TaskName has no Exec action, refusing to overwrite" }
    $exec.Command = $PythonW
    $exec.Arguments = $GuardArgs
    Register-ScheduledTask -TaskName $TaskName -Xml $doc.OuterXml -Force | Out-Null
    Write-Host "[OK] updated $TaskName guard command"
} else {
    $userFull = if ($User.Contains('\')) { $User } else { "$env:COMPUTERNAME\$User" }
    $action = New-ScheduledTaskAction -Execute $PythonW -Argument $GuardArgs -WorkingDirectory $CollectorRoot
    $logon = New-ScheduledTaskTrigger -AtLogOn -User $userFull
    $logon.Delay = 'PT1M'
    $repeat = New-ScheduledTaskTrigger -Once -At (Get-Date) `
        -RepetitionInterval (New-TimeSpan -Minutes 5) `
        -RepetitionDuration (New-TimeSpan -Days 3650)
    $principal = New-ScheduledTaskPrincipal -UserId $userFull -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($logon, $repeat) `
        -Principal $principal -Settings $settings -Force | Out-Null
    Write-Host "[OK] created interactive task $TaskName ($userFull)"
}

$task = Get-ScheduledTask -TaskName $TaskName
if ($task.Principal.LogonType -notin @('Interactive', 'InteractiveToken')) {
    throw "task $TaskName is not InteractiveToken; MT5 IPC would fall into Session 0"
}
Start-ScheduledTask -TaskName $TaskName
Write-Host ("[OK] LogonType={0} RunLevel={1} State={2}" -f $task.Principal.LogonType, $task.Principal.RunLevel, $task.State)

# Bounded health wait (guard starts collector asynchronously; MT5 terminal must be logged in)
$ready = $false
for ($i = 0; $i -lt 12; $i++) {
    try {
        $r = Invoke-WebRequest -Uri 'http://127.0.0.1:9099/health' -UseBasicParsing -TimeoutSec 2
        if ($r.StatusCode -eq 200) { $ready = $true; break }
    } catch { }
    Start-Sleep -Seconds 5
}
if ($ready) { Write-Host '[OK] http://127.0.0.1:9099/health is UP' }
else { Write-Host '[WARN] health not ready within 60s; check MT5 terminal login and <root>\logs\guard.log' }
