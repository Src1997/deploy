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
# 前置：ssh alias（默认 winvm，可用 -SshHost 指定），目标机已有部署骨架
#       （远程目录默认 C:/deploy，可用 -RemoteDeployRoot 改成其他盘/目录）。
# ══════════════════════════════════════════════════════════════════

param(
    [Parameter(Position = 0, Mandatory)]
    [string[]]$Components,
    [string]$Target = 'server-baota-win',
    [string]$SshHost = 'winvm',
    [string]$RemoteDeployRoot = 'C:/deploy',
    [string]$EnvFile = '',
    [switch]$SkipPack,
    [switch]$NoRestart,
    [switch]$Yes
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
# -Components 是 string[]，但命令行 "a,b" 在不同 shell/调用方式下可能仍是单个元素。
$Components = @($Components | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
if (-not $Components.Count) { throw '至少指定一个组件' }
$DeployDir = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot '_ps-common.ps1')
# config_loader 需要 Python 3.11+；Get-Python 可发现 WorkBuddy/PATH 解释器，
# 将其目录临时前置给子进程，避免把某个用户的固定版本目录写死在脚本里。
$hostPython = Get-Python
$env:PATH = "$(Split-Path $hostPython -Parent);$env:PATH"
$RemoteDeployRoot = $RemoteDeployRoot.TrimEnd('/')
$remoteScripts = "$RemoteDeployRoot/scripts"
$remotePackages = "$RemoteDeployRoot/dist/packages"

function Step([string]$m) { Write-Host "`n[*] $m" -ForegroundColor Cyan }
function Ok([string]$m)   { Write-Host "  [OK] $m" -ForegroundColor Green }

# ── 1. 同步部署器脚本 + 项目配置 + env 模板（tar→scp→远端解包）──
# 注意：不能用 `tar -czf - | ssh ... "tar -xzf -"` 管道方式——Windows OpenSSH
# 会污染二进制 stdin（2026-12-08 实证报 Unrecognized archive format）。
Step "同步 scripts/ project-configs/ → $SshHost`:$RemoteDeployRoot"
$tmpTar = Join-Path $env:TEMP 'deploy-sync.tgz'
tar -czf $tmpTar -C $DeployDir scripts project-configs
if ($LASTEXITCODE -ne 0) { throw '本地打包失败' }
scp -q $tmpTar "${SshHost}:$RemoteDeployRoot/.sync-scripts.tgz"
if ($LASTEXITCODE -ne 0) { throw '脚本同步传输失败' }
$remoteWinRoot = $RemoteDeployRoot.Replace('/', '\')
ssh $SshHost "tar -xzf $RemoteDeployRoot/.sync-scripts.tgz -C $RemoteDeployRoot && del /f /q $remoteWinRoot\.sync-scripts.tgz"
if ($LASTEXITCODE -ne 0) { throw '脚本同步失败' }
Ok 'scripts/ + project-configs/ 已同步'

Step "同步 assets/*.env.example → $RemoteDeployRoot/configs"
# 全新机器可能只有 scripts/dist，没有 configs；tar 不会自动创建抽取目标根目录。
ssh $SshHost "if not exist $RemoteDeployRoot/configs mkdir $RemoteDeployRoot/configs"
if ($LASTEXITCODE -ne 0) { throw "远端 configs 目录创建失败: $RemoteDeployRoot/configs" }
# 只同步顶层 env 模板：assets/win 下有 ~1.1GB 安装包与一次性诊断归档
# （.gitignore 规定大安装包走独立 scp 投放到目标机 assets/win，不随部署通道同步），
# 整目录 tar 会让每次部署白传 1GB+（2026-12-21 工具箱梳理）。
$assetsStage = Join-Path $env:TEMP ("deploy-assets-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $assetsStage -Force | Out-Null
try {
    Copy-Item (Join-Path $DeployDir 'assets\*.env.example') $assetsStage
    tar -czf $tmpTar -C $assetsStage .
    if ($LASTEXITCODE -ne 0) { throw '本地打包失败（env 模板）' }
    scp -q $tmpTar "${SshHost}:$RemoteDeployRoot/.sync-assets.tgz"
    if ($LASTEXITCODE -ne 0) { throw 'env 模板传输失败' }
    ssh $SshHost "tar -xzf $RemoteDeployRoot/.sync-assets.tgz -C $RemoteDeployRoot/configs && del /f /q $remoteWinRoot\.sync-assets.tgz"
    if ($LASTEXITCODE -ne 0) { throw 'env 模板远端解包失败' }
    Ok 'env 模板已同步'
} finally {
    Remove-Item $assetsStage -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item $tmpTar -ErrorAction SilentlyContinue
}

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
    scp $pkg.FullName "${SshHost}:$remotePackages/"
    if ($LASTEXITCODE -ne 0) { throw "传包失败: $($pkg.Name)" }
    Ok "$($pkg.Name) → $remotePackages/"
}

# ── 4. 目标机部署 ──
Step "目标机部署: $($Components -join ', ')"
$deployArgs = @('powershell', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
    "$remoteScripts/deploy-win-baota.ps1", ($Components -join ','), '-Target', $Target)
if ($EnvFile) { $deployArgs += @('-EnvFile', $EnvFile) }
if ($NoRestart) { $deployArgs += '-NoRestart' }
if ($Yes) { $deployArgs += '-Yes' }
ssh $SshHost ($deployArgs -join ' ')
$code = $LASTEXITCODE
Write-Host ''
if ($code -eq 0) { Write-Host '✅ 部署成功' -ForegroundColor Green }
else { Write-Host "❌ 部署失败 exit=$code（目标机输出见上）" -ForegroundColor Red }
exit $code
