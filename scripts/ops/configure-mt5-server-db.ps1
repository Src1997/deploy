# ══════════════════════════════════════════════════════════════════
# configure-mt5-server-db.ps1 — 纯 Windows 服务器 MT5 DB 模式收敛
#
# 适用：MT5 终端与 financial-api/PostgreSQL 同机，账号必须入库、桥直接写
# fin_mt5_* 表。客户本地采集器不要运行本脚本：客户模式必须保持
# uploader.enabled=true、accounts_from_db=false、persist_to_db=false。
#
# 本脚本只收敛 ini 模式开关，不迁移账号密码。首次从 accounts.json 导入请用
# mt5-bridge/scripts/migrate_password_encrypt.py --accounts-json ...，并确保
# API env 与桥 env 使用同一个 EA_MT5_PASSWORD_FERNET_KEY。
# ══════════════════════════════════════════════════════════════════
param(
    [string]$EnvFile = '',
    [string]$PackageDir = '',
    [string]$ConfigPath = '',
    [switch]$Plan
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$scriptsRoot = Split-Path $PSScriptRoot -Parent
$deployRoot = Split-Path $scriptsRoot -Parent
. (Join-Path $scriptsRoot '_ps-common.ps1')

if (-not $EnvFile) { $EnvFile = Join-Path $deployRoot 'deploy.env.server-baota-win' }
if (-not (Test-Path $EnvFile)) { W-Err "env 不存在: $EnvFile"; exit 2 }
$cfg = @{}
foreach ($line in (Read-TextFile $EnvFile) -split "`r?`n") {
    $t = $line.Trim()
    if (-not $t -or $t.StartsWith('#') -or -not $t.Contains('=')) { continue }
    $k, $v = $t.Split('=', 2)
    $cfg[$k.Trim()] = $v.Trim().Trim('"').Trim("'")
}
if (-not $PackageDir) {
    $base = ($cfg['PROJECT_BASE'] -replace '/', '\').TrimEnd('\')
    if (-not $base) { $base = Join-Path $env:SystemDrive 'wwwroot\project' }
    $PackageDir = Join-Path $base 'mt5-bridge\package'
}
if (-not $ConfigPath) { $ConfigPath = Join-Path $PackageDir 'config\config.ini' }
$ConfigPath = ($ConfigPath -replace '/', '\')
if (-not (Test-Path $ConfigPath)) { W-Err "config.ini 不存在: $ConfigPath"; exit 2 }
if (-not $cfg['PG_PASSWORD']) { W-Err 'PG_PASSWORD 未配置；桥无法直写数据库'; exit 2 }
if (-not $cfg['EA_MT5_PASSWORD_FERNET_KEY']) {
    W-Err 'EA_MT5_PASSWORD_FERNET_KEY 未配置；必须与 API env 同值，且不能在已有密文后轮换'
    exit 2
}

$expected = @{
    database = [ordered]@{
        host = '127.0.0.1'
        port = if ($cfg['PG_PORT']) { $cfg['PG_PORT'] } else { '5432' }
        user = if ($cfg['PG_USER']) { $cfg['PG_USER'] } else { 'root' }
        database = if ($cfg['POSTGRES_DB']) { $cfg['POSTGRES_DB'] } else { 'quant_zc' }
        accounts_from_db = 'true'
        persist_to_db = 'true'
    }
    uploader = [ordered]@{ enabled = 'false' }
    preflight = [ordered]@{ check_cloud = 'false' }
    redis = [ordered]@{ feed_enabled_override = '' }
}

$lines = [System.Collections.Generic.List[string]]::new()
foreach ($line in (Read-TextFile $ConfigPath) -split "`r?`n") { $lines.Add($line) }
$sections = @{}
$current = ''
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match '^\s*\[([^\]]+)\]') {
        $current = $Matches[1].Trim().ToLowerInvariant()
        if (-not $sections.ContainsKey($current)) { $sections[$current] = @() }
        $sections[$current] += $i
    }
}
$changes = [System.Collections.Generic.List[string]]::new()
function Set-IniValue([string]$Section, [string]$Key, [string]$Value) {
    $header = "[$Section]"
    $sectionIndex = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i].Trim().ToLowerInvariant() -eq $header.ToLowerInvariant()) { $sectionIndex = $i; break }
    }
    if ($sectionIndex -lt 0) {
        if ($lines.Count -and $lines[$lines.Count - 1].Trim()) { $lines.Add('') }
        $lines.Add($header)
        $sectionIndex = $lines.Count - 1
    }
    $end = $lines.Count
    for ($i = $sectionIndex + 1; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*\[[^\]]+\]') { $end = $i; break }
    }
    $keyPattern = '^\s*;?\s*' + [regex]::Escape($Key) + '\s*='
    for ($i = $sectionIndex + 1; $i -lt $end; $i++) {
        if ($lines[$i] -match $keyPattern) {
            $newLine = if ($Value) { "$Key = $Value" } else { ";$Key =" }
            if ($lines[$i] -ne $newLine) {
                $changes.Add("$Section.$Key")
                $lines[$i] = $newLine
            }
            return
        }
    }
    $insertAt = $end
    while ($insertAt -gt $sectionIndex + 1 -and -not $lines[$insertAt - 1].Trim()) { $insertAt-- }
    $newLine = if ($Value) { "$Key = $Value" } else { ";$Key =" }
    $lines.Insert($insertAt, $newLine)
    $changes.Add("$Section.$Key")
}

foreach ($section in $expected.Keys) {
    foreach ($key in $expected[$section].Keys) {
        Set-IniValue $section $key $expected[$section][$key]
    }
}
# reuse_session 只在单账号手工登录终端时使用；服务器 DB 多账号模式必须关闭，
# 否则桥只采集终端当前会话的一个账号。
Set-IniValue 'uploader' 'reuse_session' 'false'

if (-not $changes.Count) {
    W-OK 'MT5 桥已是服务器 DB 模式，无需修改'
    exit 0
}
$changes | Select-Object -Unique | ForEach-Object { W-Info "将更新 $_" }
if ($Plan) { W-Warn 'Plan 模式：未写入'; exit 0 }
$backup = "$ConfigPath.bak-$(Get-Date -Format yyyyMMdd-HHmmss)"
Copy-Item $ConfigPath $backup -Force
Write-TextFile -Path $ConfigPath -Value ($lines -join "`r`n") -NoNewline
W-OK "已切换为 accounts_from_db=true / persist_to_db=true / uploader.enabled=false；备份: $backup"
W-Warn '重启 MT5BridgeA 后检查 /health：accountsFromDb=true, dbPersistEnabled=true, uploaderEnabled=false'
