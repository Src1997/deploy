# ══════════════════════════════════════════════════════════════════
# deploy-to-winvm.ps1 — 开发机一键部署到 WinServer（baota-win 通道封装）
#
# 解决的问题：手动流程 = pack → scp 包 → 手工同步 scripts/project-configs →
# SSH 跑部署器。忘同步脚本/配置会让目标机跑旧逻辑（2026-12-08 实证踩坑）。
# 本脚本把「同步脚本+配置 → 打包 → 传包 → 目标机部署」串成一步。
#
# 用法（开发机）：
#   powershell -File scripts\deploy-to-winvm.ps1 mt5-bridge
#   powershell -File scripts\deploy-to-winvm.ps1 financial-api -SkipPack
#   powershell -File scripts\deploy-to-winvm.ps1 financial-api,mt5-bridge
#
# 前置：ssh alias `winvm`（~/.ssh/config），目标机已有 C:\deploy 骨架。
# ══════════════════════════════════════════════════════════════════

param(
    [Parameter(Position = 0, Mandatory)]
    [string[]]$Components,
    [string]$Target = 'server-baota-win',
    [string]$SshHost = 'winvm',
    [switch]$SkipPack,
    [switch]$NoRestart,
    [switch]$Yes
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$DeployDir = Split-Path $PSScriptRoot -Parent
$env:PATH = 'C:\Users\Administrator\.workbuddy\binaries\python\versions\3.13.12;' + $env:PATH

function Step([string]$m) { Write-Host "`n[*] $m" -ForegroundColor Cyan }
function Ok([string]$m)   { Write-Host "  [OK] $m" -ForegroundColor Green }

# ── 1. 同步部署器脚本 + 项目配置 + env 模板（tar→scp→远端解包）──
# 注意：不能用 `tar -czf - | ssh ... "tar -xzf -"` 管道方式——Windows OpenSSH
# 会污染二进制 stdin（2026-12-08 实证报 Unrecognized archive format）。
Step '同步 scripts/ project-configs/ → VM C:\deploy'
$tmpTar = Join-Path $env:TEMP 'deploy-sync.tgz'
tar -czf $tmpTar -C $DeployDir scripts project-configs
if ($LASTEXITCODE -ne 0) { throw '本地打包失败' }
scp -q $tmpTar "${SshHost}:C:/deploy/.sync-scripts.tgz"
if ($LASTEXITCODE -ne 0) { throw '脚本同步传输失败' }
ssh $SshHost "tar -xzf C:/deploy/.sync-scripts.tgz -C C:/deploy && del C:\deploy\.sync-scripts.tgz"
if ($LASTEXITCODE -ne 0) { throw '脚本同步失败' }
Ok 'scripts/ + project-configs/ 已同步'

Step '同步 assets/*.env.example → VM C:\deploy\configs'
tar -czf $tmpTar -C (Join-Path $DeployDir 'assets') .
if ($LASTEXITCODE -ne 0) { throw '本地打包失败（assets）' }
scp -q $tmpTar "${SshHost}:C:/deploy/.sync-assets.tgz"
if ($LASTEXITCODE -ne 0) { throw 'env 模板传输失败' }
ssh $SshHost "tar -xzf C:/deploy/.sync-assets.tgz -C C:/deploy/configs && del C:\deploy\.sync-assets.tgz"
Ok 'env 模板已同步'
Remove-Item $tmpTar -ErrorAction SilentlyContinue

# ── 2. 打包（除非 -SkipPack）──
if (-not $SkipPack) {
    Step "打包: $($Components -join ', ')"
    & (Join-Path $PSScriptRoot 'pack.ps1') ($Components -join ',')
    if ($LASTEXITCODE -ne 0) { throw '打包失败' }
} else { Step '跳过打包（-SkipPack）' }

# ── 3. 传最新包 ──
$pkgDir = Join-Path $DeployDir 'dist\packages'
foreach ($c in $Components) {
    $pkg = Get-ChildItem $pkgDir -Filter "$c-*.tar.gz" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $pkg) { throw "找不到 $c 的包（先跑 pack.ps1 或去掉 -SkipPack）" }
    Step "传包 $($pkg.Name)"
    scp $pkg.FullName "${SshHost}:C:/deploy/dist/packages/"
    if ($LASTEXITCODE -ne 0) { throw "传包失败: $($pkg.Name)" }
    Ok "$($pkg.Name) → C:\deploy\dist\packages\"
}

# ── 4. 目标机部署 ──
Step "目标机部署: $($Components -join ', ')"
$deployArgs = @('powershell', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
    'C:/deploy/scripts/deploy-win-baota.ps1') + $Components + @('-Target', $Target)
if ($NoRestart) { $deployArgs += '-NoRestart' }
if ($Yes) { $deployArgs += '-Yes' }
ssh $SshHost ($deployArgs -join ' ')
$code = $LASTEXITCODE
Write-Host ''
if ($code -eq 0) { Write-Host '✅ 部署成功' -ForegroundColor Green }
else { Write-Host "❌ 部署失败 exit=$code（目标机输出见上）" -ForegroundColor Red }
exit $code
