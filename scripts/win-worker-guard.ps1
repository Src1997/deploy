# Worker guard for financial-api (winvm) - runs via schtasks every 5 minutes.
# Ensures arq worker is alive; starts streaming worker only when crawler is
# enabled in this deployment (APP_ROLE=api -> streaming exits by design).
# 2026-11-27: winvm never had workers deployed; /health/detailed degraded
# because arq heartbeat was missing. This guard makes arq persistence durable
# across VM reboots (same pattern as mt5-bridge schtasks guard).
# NOTE: when started by this guard, workers are children of the invoking
# session - a guard run manually over ssh produces workers that die with the
# ssh session. Always trigger via `schtasks /run /tn financial-workers-guard`.

$ErrorActionPreference = 'Continue'
$ScriptsDir = $PSScriptRoot
$DeployRoot = Split-Path $ScriptsDir -Parent
. (Join-Path $ScriptsDir '_ps-common.ps1')

# 路径来源优先级：面板 financial-api 项目 DIR → 唯一可用的 env PROJECT_BASE →
# 脚本相邻部署根下的标准布局。禁止把 wwwroot 或 deploy 固定在 C 盘。
$projectBase = $null
$envFiles = @()
if ($env:DEPLOY_ENV_FILE) {
    $envFiles += $env:DEPLOY_ENV_FILE
} elseif (Test-Path (Join-Path $DeployRoot 'deploy.env')) {
    $envFiles += (Join-Path $DeployRoot 'deploy.env')
} else {
    $envFiles += @(Get-ChildItem $DeployRoot -Filter 'deploy.env.*' -File -ErrorAction SilentlyContinue)
}
if ($envFiles.Count -eq 1 -and (Test-Path ([string]$envFiles[0]))) {
    foreach ($line in (Read-TextFile ([string]$envFiles[0])) -split "`r?`n") {
        if ($line -match '^\s*PROJECT_BASE\s*=\s*(.+?)\s*$') {
            $projectBase = $Matches[1].Trim('"').Trim("'") -replace '/', '\'
        }
    }
}

$pkg = $null
$btRoot = Resolve-BtSoftRoot
$serviceJson = Join-Path $btRoot 'python_site\financial-api\service.json'
if (Test-Path $serviceJson) {
    try {
        $service = Read-TextFile $serviceJson | ConvertFrom-Json
        $dirEnv = @($service.envs) | Where-Object { $_ -match '^DIR=' } | Select-Object -First 1
        if ($dirEnv) { $pkg = ($dirEnv -replace '^DIR=', '') }
    } catch { }
}
if (-not $pkg -and $projectBase) {
    $pkg = Join-Path $projectBase 'financial\financial-api\package\package'
}
if (-not $pkg) {
    $pkg = Join-Path $DeployRoot 'wwwroot\project\financial\financial-api\package\package'
}
$py = Join-Path $pkg '.venv\Scripts\python.exe'

# Package mid-deploy or venv missing -> skip this cycle.
if (-not (Test-Path $py)) { exit 0 }
$logs = Join-Path $pkg 'logs'
New-Item $logs -ItemType Directory -Force | Out-Null

# w4 (2026-11-27): startup grace period exemption.
# The schtasks cadence (every 5 min) can land inside a deployment window:
# package files are being overwritten while the venv already exists, so the
# guard would start workers against half-written code. Two exemptions:
#   1. `worker-guard.nowait` marker - written by deploy-win-baota.ps1 right
#      before the deploy-end trigger; package copy is complete there, so skip
#      the mid-deploy mtime check for this single cycle (marker consumed).
#   2. Any non-venv package file written within the last 90s -> mid-deploy,
#      skip this cycle.
$nowaitFlag = Join-Path $ScriptsDir 'worker-guard.nowait'
$skipDeployCheck = $false
if (Test-Path $nowaitFlag) {
    $skipDeployCheck = $true
    Remove-Item $nowaitFlag -Force -ErrorAction SilentlyContinue
}
if (-not $skipDeployCheck) {
    $latest = Get-ChildItem $pkg -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch '\\(\.venv|logs)\\' -and $_.Name -notlike '*.pyc' } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($latest -and (((Get-Date) - $latest.LastWriteTime).TotalSeconds -lt 90)) {
        Write-Output ("{0} package mid-deploy (recent write: {1}) -> skip this cycle" -f (Get-Date -Format s), $latest.FullName)
        exit 0
    }
}

# --- arq worker guard ---
$arq = Get-CimInstance Win32_Process -Filter "Name = 'python.exe'" |
    Where-Object { $_.CommandLine -match 'worker\.settings\.WorkerSettings' }
if (-not $arq) {
    Start-Process -FilePath $py -ArgumentList '-m', 'arq', 'worker.settings.WorkerSettings' `
        -WorkingDirectory $pkg -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $logs 'arq-worker.out.log') `
        -RedirectStandardError (Join-Path $logs 'arq-worker.err.log')
    Write-Output ("{0} arq worker started" -f (Get-Date -Format s))
}

# --- streaming worker guard (crawler-enabled deployments only) ---
$envFile = Join-Path $pkg '.env'
$appRole = 'all'
$crawlerEnabled = $true
if (Test-Path $envFile) {
    Get-Content $envFile | ForEach-Object {
        if ($_ -match '^\s*APP_ROLE\s*=\s*(.+)\s*$') { $appRole = $Matches[1].Trim().Trim('"') }
        if ($_ -match '^\s*CRAWLER_ENABLED\s*=\s*(.+)\s*$') {
            $crawlerEnabled = ($Matches[1].Trim().Trim('"') -notmatch '^(?i)(false|0|no)$')
        }
    }
}
$crawlerOn = ($appRole -ne 'api') -and $crawlerEnabled

# --- crawler scheduler guard (enqueues flash_news / headline / news_detail_batch into arq) ---
$sched = Get-CimInstance Win32_Process -Filter "Name = 'python.exe'" |
    Where-Object { $_.CommandLine -match 'app\.crawler scheduler' }
if ($crawlerOn -and -not $sched) {
    Start-Process -FilePath $py -ArgumentList '-m', 'app.crawler', 'scheduler' `
        -WorkingDirectory $pkg -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $logs 'crawler-scheduler.out.log') `
        -RedirectStandardError (Join-Path $logs 'crawler-scheduler.err.log')
    Write-Output ("{0} crawler scheduler started" -f (Get-Date -Format s))
}

$stream = Get-CimInstance Win32_Process -Filter "Name = 'python.exe'" |
    Where-Object { $_.CommandLine -match 'worker\.streaming' }
if ($crawlerOn -and -not $stream) {
    Start-Process -FilePath $py -ArgumentList '-m', 'worker.streaming' `
        -WorkingDirectory $pkg -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $logs 'streaming-worker.out.log') `
        -RedirectStandardError (Join-Path $logs 'streaming-worker.err.log')
    Write-Output ("{0} streaming worker started" -f (Get-Date -Format s))
}
