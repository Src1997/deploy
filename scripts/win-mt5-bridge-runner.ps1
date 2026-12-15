# ══════════════════════════════════════════════════════════════════
# win-mt5-bridge-runner.ps1 — user-session MT5 桥的受控启动包装
#
# 由已登录桌面的 Administrator 计划任务调用（MT5 IPC 不能跑在 Session 0）。
# 只从 deploy.env 读取机器密钥并注入进程环境；不把密码/token 写入命令行、
# 日志或 config.ini。服务器 DB 模式与客户本地 HTTP 模式共用本包装：
#   - 服务器 DB：PG_PASSWORD + EA_MT5_PASSWORD_FERNET_KEY 必需；
#   - 客户本地：通常还需 MT5_BRIDGE_UPLOADER_TOKEN（由目标 env 提供）。
#
# 用法：
#   powershell -File win-mt5-bridge-runner.ps1 `
#     -EnvFile C:\deploy\deploy.env.serverA-win `
#     -PackageDir C:\wwwroot\project\mt5-bridge\package
# ══════════════════════════════════════════════════════════════════
param(
    [string]$EnvFile = '',
    [string]$PackageDir = '',
    [string]$ConsoleLog = ''
)

$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$scriptsRoot = Split-Path $PSScriptRoot -Parent
$deployRoot = Split-Path $scriptsRoot -Parent
. (Join-Path $PSScriptRoot '_ps-common.ps1')

if (-not $EnvFile) {
    $EnvFile = Join-Path $deployRoot 'deploy.env.server-baota-win'
}
if (-not (Test-Path $EnvFile)) {
    Write-Host "[ERR] MT5 runner env not found: $EnvFile" -ForegroundColor Red
    exit 2
}

$cfg = @{}
foreach ($line in (Read-TextFile $EnvFile) -split "`r?`n") {
    $t = $line.Trim()
    if (-not $t -or $t.StartsWith('#') -or -not $t.Contains('=')) { continue }
    $k, $v = $t.Split('=', 2)
    $cfg[$k.Trim()] = $v.Trim().Trim('"').Trim("'")
}

if (-not $PackageDir) {
    $projectBase = ($cfg['PROJECT_BASE'] -replace '/', '\').TrimEnd('\')
    if (-not $projectBase) { $projectBase = Join-Path $env:SystemDrive 'wwwroot\project' }
    $PackageDir = Join-Path $projectBase 'mt5-bridge\package'
}
$PackageDir = ($PackageDir -replace '/', '\')
$python = Join-Path $PackageDir '.venv\Scripts\python.exe'
if (-not (Test-Path $python)) {
    Write-Host "[ERR] MT5 bridge venv not found: $python" -ForegroundColor Red
    exit 2
}
if (-not $ConsoleLog) { $ConsoleLog = Join-Path $deployRoot 'mt5-bridge-console.log' }

# 服务器 DB 直写所需密钥；空值留给 settings.py 明确报错，不在此打印。
$env:MT5_BRIDGE_DB_PASSWORD = $cfg['PG_PASSWORD']
$env:MT5_BRIDGE_FERNET_KEY = $cfg['EA_MT5_PASSWORD_FERNET_KEY']
$env:MT5_BRIDGE_REDIS_PASSWORD = $cfg['REDIS_PASSWORD']
if ($cfg['MT5_BRIDGE_API_TOKEN']) { $env:MT5_BRIDGE_API_TOKEN = $cfg['MT5_BRIDGE_API_TOKEN'] }
if ($cfg['MT5_BRIDGE_UPLOADER_TOKEN']) {
    $env:MT5_BRIDGE_UPLOADER_TOKEN = $cfg['MT5_BRIDGE_UPLOADER_TOKEN']
} else {
    Remove-Item Env:MT5_BRIDGE_UPLOADER_TOKEN -ErrorAction SilentlyContinue
}

"=== START $(Get-Date -Format s) SESSION=$((Get-Process -Id $PID).SessionId) ===" |
    Out-File $ConsoleLog -Encoding UTF8
Set-Location $PackageDir
& $python svc_entry.py debug *>> $ConsoleLog
$code = $LASTEXITCODE
"=== END $(Get-Date -Format s) EXIT=$code ===" | Out-File $ConsoleLog -Append -Encoding UTF8
exit $code
