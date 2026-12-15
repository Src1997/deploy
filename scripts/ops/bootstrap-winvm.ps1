# ══════════════════════════════════════════════════════════════════
# bootstrap-winvm.ps1 — Windows 新机初始化（宝塔面板 → 可部署状态）
#
# 定位：新装 WinServer + 宝塔的机器，一条命令到达「可用 baota-win 通道
# 正常部署」的状态。幂等（可重复跑，已就位的步骤自动跳过）。
#
# 两阶段（2026-12-08 需求对齐 R2）：
#   -Plan   只检查不改动 → 输出【人工待办清单】（面板 UI 依赖项）+【将自动执行项】
#   -Apply  执行全部自动步骤（人工项缺失时 fail loud 指路）
#
# 人工清单（面板 UI 依赖，无法自动化）：
#   ① 宝塔面板安装并登录（无静默安装，2025-11 实证）
#   ② 软件商店：nginx / Redis / PostgreSQL管理器 / Python管理器
#   ③ 系统级 CPython 3.11+（★面板「Python环境管理」全是 PyPy，不能用作 venv 基座）
#   ④ 面板设置 → API 接口开启
#
# ★ 版本陷阱（实证，详见 docs/baota-win-manual.md §10.1）：
#   - 面板 Python 环境管理器 30 个版本全是 PyPy → venv 基座固定系统 CPython
#   - ★PG 单一路径：面板原生安装（2019 白名单放行 15.1，bt.cn 仓库实证存在）。
#     2022/2025 白名单只放 11，应用 schema 要 PG15+ → 版本硬门槛直接拒绝并提示
#     重装 Server 2019（fail loud，不做现场绕行/补丁——2026-12-08 拍板）
#   - 面板 API 密钥重装即变 → 自动读 config/api.json 回填 env
#
# 用法（目标机执行）：
#   powershell -ExecutionPolicy Bypass -File C:\deploy\scripts\ops\bootstrap-winvm.ps1 -Plan
#   powershell -ExecutionPolicy Bypass -File C:\deploy\scripts\ops\bootstrap-winvm.ps1 -Apply [-SkipPG] [-PGVersion 15.1]
# ══════════════════════════════════════════════════════════════════

param(
    [ValidateSet('Plan', 'Apply')]
    [string]$Mode = 'Plan',
    [string]$EnvFile = '',
    [switch]$SkipPG,
    # PG 版本：默认取 env PG_VERSION（2019 面板原生 15.1）
    [string]$PGVersion = '',
    [switch]$Plan,
    [switch]$Apply
)
# ★PS5.1 -File 下未知命名参数不报错、静默落进 $args（2026-12-08 实证：-Apply 假跑成 Plan exit 0）
#   → 显式开关 + $args 非空即 fail loud
if ($Apply) { $Mode = 'Apply' }
elseif ($Plan) { $Mode = 'Plan' }
if ($args.Count -gt 0) {
    Write-Host "[ERR] 未知参数: $($args -join ' ') —— 用法：-Mode Apply / -Apply / -Plan" -ForegroundColor Red
    exit 2
}

$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
. (Join-Path (Split-Path $PSScriptRoot -Parent) '_ps-common.ps1')
$scriptsRoot = Split-Path $PSScriptRoot -Parent
$deployRoot = Split-Path $scriptsRoot -Parent
if (-not $EnvFile) { $EnvFile = Join-Path $deployRoot 'deploy.env.server-baota-win' }
$script:ManualTodos = @()   # 人工待办（面板 UI 依赖）
$script:AutoTodos = @()     # Apply 将执行的项
$script:Fail = @()
$script:OkCount = 0

function W-Step([string]$m) { Write-Host "`n[*] $m" -ForegroundColor Cyan }
function W-Ok([string]$m)   { $script:OkCount++; Write-Host "  [OK] $m" -ForegroundColor Green }
function W-Warn([string]$m) { Write-Host "  [!] $m" -ForegroundColor Yellow }
function W-Err([string]$m)  { $script:Fail += $m; Write-Host "  [ERR] $m" -ForegroundColor Red }
function W-Manual([string]$m) { $script:ManualTodos += $m; Write-Host "  [人工] $m" -ForegroundColor Magenta }

# ── 0. env 装载 ──
if (-not (Test-Path $EnvFile)) { Write-Host "[ERR] env 不存在: $EnvFile" -ForegroundColor Red; exit 1 }
$Cfg = @{}
# ★ 必须 -Encoding UTF8：env 含中文注释且无 BOM，PS5.1 默认按 GBK 读会吞 CRLF
#   （UTF-8 尾字节被 GBK 当双字节前导 → 注释与下一行合并 → 紧随的键丢失，2026-12-08 实证）
foreach ($line in (Get-Content $EnvFile -Encoding UTF8) -split "`r?`n") {
    $t = $line.Trim()
    if (-not $t -or $t.StartsWith('#') -or -not $t.Contains('=')) { continue }
    $k, $v = $t.Split('=', 2)
    $Cfg[$k.Trim()] = $v.Trim().Trim('"').Trim("'")
}
$ProjectBase = ($Cfg['PROJECT_BASE'] -replace '/', '\').TrimEnd('\')
$WinPython = ($Cfg['WIN_PYTHON'] -replace '/', '\')
$confRoot = ($Cfg['BT_NGINX_CONF'] -replace '/', '\')

# ── PG 参数（env 驱动）──
# ★单一路径（2026-12-08 拍板）：PG 一律面板原生安装，无交付包/安装器绕行。
#   OS 白名单硬门槛：面板（pgsql_manager）按 OS 放行 PG 版本 + bt.cn 仓库实证——
#   2019/2016 白名单到 15（bt.cn 有 postgresql-15.1 包）；2022/2025 只有 11，
#   应用 schema 需 PG15+ → 版本不对不部署，直接提示重装 Server 2019（fail loud，
#   不做现场补丁/绕行——工具箱只维护一条已实证路径）。
$PgPanelWhitelist = @{ '2019' = '15.1'; '2016' = '15.1'; '2012' = '11.9'; '2022' = '11.9'; '2025' = '11.9' }
if (-not $PGVersion) { $PGVersion = if ($Cfg['PG_VERSION']) { $Cfg['PG_VERSION'] } else { '15.1' } }
$pgMajor = $PGVersion.Split('.')[0]
$pgSvcName = if ($Cfg['PG_SERVICE_NAME']) { $Cfg['PG_SERVICE_NAME'] } else { "postgresql-x64-$pgMajor" }
Write-Host "═══ bootstrap-winvm · Mode=$Mode ═══" -ForegroundColor Cyan
Write-Host "env: $EnvFile"
Write-Host "PROJECT_BASE = $ProjectBase"

# ── 面板 API 客户端（token 自适应）──
function Get-Md5Hex([string]$Text) {
    $md5 = [System.Security.Cryptography.MD5CryptoServiceProvider]::new()
    ([BitConverter]::ToString($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))) -replace '-', '').ToLower()
}
# 面板可装任意盘/目录：env BT_SOFT_ROOT → nginx conf/btPanel 服务 → 固定磁盘探测。
$btRoot = Resolve-BtSoftRoot -ConfiguredRoot $Cfg['BT_SOFT_ROOT'] -NginxConf $confRoot
$pgBin = if ($Cfg['PG_ROOT']) { ($Cfg['PG_ROOT'] -replace '/', '\') } else { Join-Path $btRoot "pgsql\$pgMajor" }
$apiJson = Join-Path $btRoot 'panel\config\api.json'
$PanelToken = $Cfg['BT_API_TOKEN']
$PanelBase = if ($Cfg['BT_PANEL_URL']) { $Cfg['BT_PANEL_URL'].TrimEnd('/') } else { 'http://127.0.0.1:8888' }
$panelReachable = $false
if (Test-Path $apiJson) {
    try {
        $live = (Get-Content $apiJson -Raw | ConvertFrom-Json).token
        if ($live -and $live -ne $PanelToken) {
            Write-Host "  [i] env 密钥与面板实时密钥不一致 → 已回填 env（$EnvFile）" -ForegroundColor DarkCyan
            $PanelToken = $live
            if ($Mode -eq 'Apply') {
                # UTF8 读写（env 含中文注释；ASCII 写会毁掉全部中文）
                [IO.File]::WriteAllText($EnvFile,
                    ((Get-Content $EnvFile -Raw -Encoding UTF8) -replace ('BT_API_TOKEN=' + [regex]::Escape($Cfg['BT_API_TOKEN'])), "BT_API_TOKEN=$live"),
                    (New-Object Text.UTF8Encoding $false))
            }
        }
        $panelReachable = $true
    } catch { Write-Host "  [!] api.json 解析失败: $($_.Exception.Message)" -ForegroundColor Yellow }
} else {
    $script:ManualTodos += "宝塔面板未安装或未初始化（$apiJson 不存在）——面板 UI 安装宝塔"
}

function Invoke-Bt([string]$Path, [hashtable]$Params) {
    # 响应解码：严格 UTF-8 优先，非法字节回落 GBK（旧面板 8.5.2 返回 GBK、新 Go 面板返回
    # UTF-8；固定 GBK 会把 UTF-8 中文读成乱码，导致中文匹配/展示全错，2026-12-08 实证）
    function Decode-Resp([byte[]]$b) {
        try { return [Text.UTF8Encoding]::new($false, $true).GetString($b) }
        catch { return [Text.Encoding]::GetEncoding('GBK').GetString($b) }
    }
    $t = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds().ToString()
    $Params['request_time'] = $t
    $Params['request_token'] = Get-Md5Hex ($t + (Get-Md5Hex $PanelToken))
    $body = ($Params.GetEnumerator() | ForEach-Object {
        "$([System.Uri]::EscapeDataString($_.Key))=$([System.Uri]::EscapeDataString([string]$_.Value))"
    }) -join '&'
    try {
        $resp = [System.Net.HttpWebRequest]::Create("$PanelBase/$Path")
        $resp.Method = 'POST'; $resp.ContentType = 'application/x-www-form-urlencoded'; $resp.Timeout = 30000
        $bytes = [Text.Encoding]::UTF8.GetBytes($body)
        $s = $resp.GetRequestStream(); $s.Write($bytes, 0, $bytes.Length); $s.Close()
        $rs = $resp.GetResponse().GetResponseStream()
        $ms = [IO.MemoryStream]::new(); $rs.CopyTo($ms); $rs.Close()
        return Decode-Resp $ms.ToArray()
    } catch {
        $r = $_.Exception.Response
        if ($r) {
            $code = [int]$r.StatusCode
            $rs = $r.GetResponseStream()
            $ms = [IO.MemoryStream]::new(); $rs.CopyTo($ms); $rs.Close()
            $txt = (Decode-Resp $ms.ToArray()); if ($txt.Length -gt 300) { $txt = $txt.Substring(0, 300) }
            return @{ http = $code; body = $txt }
        }
        return @{ http = 0; body = $_.Exception.Message }
    }
}
function Test-BtRoute([string]$Path) {
    # Invoke-Bt 将 HTTP 错误转成 @{http;body}，不能把任意错误都当成路由存在。
    $r = Invoke-Bt $Path @{ __probe__ = '1' }
    if ($r -is [string]) { return $true }
    if ($r.http -eq 0 -or $r.http -eq 404) { return $false }
    if ($r.body -match 'Invalid action|not found|不存在|无效') { return $false }
    return $true
}
function Resolve-SiteId([string]$Name) {
    # 优先 env 已知 id，失效则扫描 get_site_info（modern-go 无可用列表路由）。
    $known = $Cfg['BT_SITE_ID']
    if ($known) {
        $info = Invoke-Bt 'site/get_site_info' @{ siteid = $known }
        if ($info -is [string] -and $info -match ('"name"\s*:\s*"' + [regex]::Escape($Name) + '"')) { return $known }
    }
    for ($i = 1; $i -le 60; $i++) {
        $info = Invoke-Bt 'site/get_site_info' @{ siteid = "$i" }
        if ($info -is [string] -and $info -match ('"name"\s*:\s*"' + [regex]::Escape($Name) + '"')) { return [string]$i }
    }
    return $null
}

# ── 1. OS / 面板版本感知 + 适配器解析 ──
Write-Host ''
Write-Host '── 1. 版本感知（R1）──' -ForegroundColor Cyan
$osVer = 'unknown'
try {
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    if ([string]$cv.ProductName -match 'Windows\s+Server\s+(\d{4})') { $osVer = $Matches[1] }
} catch { }
Write-Host "  目标机 OS : Windows Server $osVer"
$knownOs = $osVer -in @('2019', '2022', '2025')
$PgPanelVer = if ($PgPanelWhitelist.ContainsKey($osVer)) { $PgPanelWhitelist[$osVer] } else { '11.9' }
Write-Host "  面板 PG 上限: $PgPanelVer（OS 白名单），目标版本 $PGVersion" -ForegroundColor DarkCyan
# ★版本硬门槛（2026-12-08 拍板：版本不对 → 提示换环境，不做现场绕行/补丁）
#   应用 schema 需 PG15+（UNIQUE NULLS DISTINCT）；面板白名单不满足 = 该 OS 不部署
#   ★2026-12-15 放宽：显式 -SkipPG 时门槛降级为警告——允许面板外自装 PG（如 EDB
#   手工安装），前提 env PG_SERVICE_NAME 指向已运行的真实 PG 服务；面板白名单
#   只约束「面板原生安装」路径，不约束用户自担责任的旁路 PG。
if ($PgPanelVer -notmatch '^15') {
    if ($SkipPG) {
        Write-Host "  [!] Windows Server $osVer 的面板 PG 白名单最高 $PgPanelVer —— 已按 -SkipPG 跳过面板 PG 路径，" -ForegroundColor Yellow
        Write-Host '      PG 由目标机自行提供（env PG_SERVICE_NAME 必须指向运行中的真实服务，迁移/写库必经此服务）。' -ForegroundColor Yellow
    } else {
        Write-Host "[ERR] Windows Server $osVer 的面板 PG 白名单最高 $PgPanelVer，无法满足应用要求的 PG15+。" -ForegroundColor Red
        Write-Host '      唯一在证可面板原生安装 PG15.1 的版本 = Windows Server 2019（2016 理论可行未验证）。' -ForegroundColor Red
        Write-Host '      请重装 Windows Server 2019 后再跑本脚本 —— 不要在此 OS 上尝试任何 PG 绕行方案。' -ForegroundColor Red
        Write-Host '      （或明确接受面板外自装 PG：加 -SkipPG）' -ForegroundColor Red
        exit 2
    }
}
if (-not $knownOs) { Write-Host '  [!] OS 不在已验证矩阵（2019/2022/2025），风险自担' -ForegroundColor Yellow }

$adapterId = 'unreachable'
if ($panelReachable) {
    if (Test-BtRoute 'site/add_site') { $adapterId = 'modern-go' }
    elseif (Test-BtRoute 'site/AddSite') { $adapterId = 'legacy-go' }
}
$adapter = $null
switch ($adapterId) {
    'modern-go' {
        $adapter = @{ SiteAdd = 'site/add_site'; PyEnvAllPypy = $true }
        Write-Host '  面板适配器: modern-go（宝塔 8.x 新 Go 后端，Server 2022/2025 实证）' -ForegroundColor Green
    }
    'legacy-go' {
        $adapter = @{ SiteAdd = 'site/AddSite'; PyEnvAllPypy = $false }
        Write-Host '  面板适配器: legacy-go（宝塔 8.5.2 旧 Go 后端，2025-11 机）' -ForegroundColor Green
    }
    'unreachable' { Write-Host '  [!] 面板 API 不可达（面板未装/未启动/API 未开启）' -ForegroundColor Yellow }
    default { Write-Host '  [!] 未识别的面板 API 形态（适配器表无此组合）' -ForegroundColor Yellow }
}

# ── 2. 人工清单检查（R2：面板 UI 依赖项）──
Write-Host ''
Write-Host '── 2. 人工清单检查（面板 UI 依赖项）──' -ForegroundColor Cyan
# ① 宝塔面板
if (Get-Service btPanel -ErrorAction SilentlyContinue) { W-Ok '宝塔面板服务运行中' }
else { W-Manual '安装并启动宝塔面板（无静默安装，UI 操作）' }
# ② 软件商店组件
foreach ($svc in 'nginx', 'redis') {
    if (Get-Service $svc -ErrorAction SilentlyContinue) { W-Ok "软件商店组件 $svc 运行中" }
    else { W-Manual "软件商店安装并启动 $svc" }
}
if (Test-Path "$btRoot\panel\plugin\pgsql_manager") { W-Ok 'PostgreSQL管理器插件已装' }
else { W-Manual '软件商店安装「PostgreSQL管理器」插件' }
# ③ 系统 CPython 3.11+
if ($WinPython -and (Test-Path $WinPython)) {
    # ★不能在 -c 里用引号：PS5.1 原生参数会剥离内嵌双引号 → NameError 误报（2026-12-08 实证）
    & $WinPython -c 'import tomllib' 2>$null
    if ($LASTEXITCODE -eq 0) { W-Ok "系统 CPython 3.11+ 可用: $WinPython" }
    else { W-Manual "$WinPython 不是 3.11+（tomllib 不可用）——安装系统级 CPython 3.11+（★不要用面板 Python 环境管理器，全是 PyPy）" }
} else { W-Manual "安装系统级 CPython 3.11+ 并把路径写进 env WIN_PYTHON（★面板 Python 环境管理器全是 PyPy，不能用）" }
# ④ API 接口
if ($panelReachable) { W-Ok '面板 API 接口开启（config/api.json 有效）' }
else { W-Manual '面板设置 → API 接口 → 开启（密钥自动从 config/api.json 读取）' }

# ── 3. 自动项现状盘点（Apply 将执行的）──
Write-Host ''
Write-Host '── 3. 自动项盘点（-Apply 执行，幂等）──' -ForegroundColor Cyan
$siteId = $Cfg['BT_SITE_ID']
$siteName = if ($Cfg['BT_WEB_SITE_NAME']) { $Cfg['BT_WEB_SITE_NAME'] } else { 'fin.local' }
$adminSiteName = if ($Cfg['BT_ADMIN_SITE_NAME']) { $Cfg['BT_ADMIN_SITE_NAME'] } else { 'financial-admin.local' }
$domain = $Cfg['DOMAIN']
$siteRoot = Join-Path $ProjectBase 'financial\financial-web\dist'
$adminRoot = Join-Path $ProjectBase 'financial\financial-admin\dist'
$siteReady = $false
if ($panelReachable -and $siteId) {
    $info = Invoke-Bt 'site/get_site_info' @{ siteid = $siteId }
    if ($info -is [string] -and $info -match '"name"\s*:') { $siteReady = $true; W-Ok "站点 #$siteId 已存在" }
}
if ($panelReachable -and -not $siteReady) {
    # env 未回填/ID 失效时按名称扫描，避免把已存在站点误列为“待创建”。
    for ($i = 1; $i -le 60 -and -not $siteReady; $i++) {
        $info = Invoke-Bt 'site/get_site_info' @{ siteid = "$i" }
        if ($info -is [string] -and $info -match ('"name"\s*:\s*"' + [regex]::Escape($siteName) + '"')) {
            $siteId = "$i"; $Cfg['BT_SITE_ID'] = "$i"; $siteReady = $true
            W-Ok "站点 $siteName 已按名称解析到 #$i"
        }
    }
}
if (-not $siteReady) { $script:AutoTodos += "创建 C 端站点 $siteName（root=$siteRoot；经适配器 $($adapter.SiteAdd)）" }
$adminSiteId = $null
if ($panelReachable) { $adminSiteId = Resolve-SiteId $adminSiteName }
if ($adminSiteId) { W-Ok "admin 独立静态项目已登记：$adminSiteName #$adminSiteId" }
else { $script:AutoTodos += "创建 admin 独立静态项目 $adminSiteName（root=$adminRoot；正式入口仍为 /admin/）" }
foreach ($f in "$confRoot\proxy\$siteName\api.conf", "$confRoot\rewrite\$siteName\admin.conf", "$confRoot\rewrite\$siteName\spa.conf") {
    if (Test-Path $f) { W-Ok "nginx 槽位已就位: $f" }
    else { $script:AutoTodos += "生成 nginx 槽位 $f + 重启 nginx" }
}
if ($domain) { W-Ok "正式域名: $domain（DNS 未解析前不申请 SSL；保留 IP/fin.local 过渡）" }
# Plan 不能只看“站点存在”：域名登记与静态 handler 漂移也要列入 Apply。
$siteDbPlan = Join-Path $btRoot 'panel\data\db\site.db'
$registryPlan = Join-Path $PSScriptRoot 'bt_site_registry.py'
$registryPythonPlan = if ($WinPython -and (Test-Path $WinPython)) { $WinPython } else { 'python' }
if ($domain -and (Test-Path $siteDbPlan)) {
    & $registryPythonPlan $registryPlan --db $siteDbPlan --site $siteName --domain $domain --check 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { W-Ok "面板域名登记已存在: $domain" }
    else { $script:AutoTodos += "在面板 site.db 登记正式域名 $domain（先备份；不改 Python project_config）" }
}
# 两个前端均为纯静态 HTML 项目；后端 financial-api 保持 Python。
# 已用面板 datalist/get_data_list?search_type=html 验证：分类正确时两站均在 HTML 列表。
foreach ($staticSite in @($siteName, $adminSiteName)) {
    if (Test-Path $siteDbPlan) {
        & $registryPythonPlan $registryPlan --db $siteDbPlan --site $staticSite --project-type html --check 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { W-Ok "前端项目分类已就位: $staticSite → HTML" }
        else { $script:AutoTodos += "将前端站点 $staticSite 校正为 HTML（保留站点 ID/目录/域名/Nginx；后端 API 不参与）" }
    }
}
foreach ($staticSite in @($siteName, $adminSiteName, 'financial-api')) {
    $vhostPlan = Join-Path $confRoot "vhost\$staticSite.conf"
    if (Test-Path $vhostPlan) {
        $vhostRaw = Get-Content $vhostPlan -Raw -Encoding UTF8
        if ($vhostRaw -match '(?m)^\s*include\s+php/00\.conf\s*;') {
            $script:AutoTodos += "移除 $staticSite 静态站点的 PHP handler"
        }
        if ($staticSite -eq $siteName -and $domain -and $vhostRaw -notmatch ('(?m)^\s*server_name\s+[^;]*' + [regex]::Escape($domain))) {
            $script:AutoTodos += "将 $domain 写入 $staticSite 的 Nginx server_name（保留过渡域名）"
        }
        if ($staticSite -eq $siteName -and $Cfg['SERVER_IP'] -and $vhostRaw -notmatch ('(?m)^\s*server_name\s+[^;]*' + [regex]::Escape($Cfg['SERVER_IP']))) {
            $script:AutoTodos += "将公网 IP $($Cfg['SERVER_IP']) 写回 C 端 server_name（避免命中默认欢迎站）"
        }
    }
}
$svcName = 'python_site_financial-api'
if (Get-Service $svcName -ErrorAction SilentlyContinue) { W-Ok "Python 项目已注册（服务 $svcName）" }
else { $script:AutoTodos += "注册 Python 项目 financial-api（面板承载壳 + 裸 venv 占位命令）" }
# 面板展示的 python_name 与实际 venv 基座分离；只对齐元数据，不改启动命令。
$script:TargetPythonName = $null
if ($panelReachable -and (Test-Path $siteDbPlan)) {
    try {
        $pythonListRaw = Invoke-Bt 'python/get_python_list' @{}
        $wantedVersion = if ($WinPython -match 'Python3(\d+)') { "3.$($Matches[1])" } else { '' }
        if ($wantedVersion -and $pythonListRaw -is [string]) {
            # PS5.1 对 JSON 数组的展开与 PS7 不同；只从原始响应提取 name，避免嵌套数组。
            $pyMatch = [regex]::Match(
                $pythonListRaw,
                '"name"\s*:\s*"(python_python' + [regex]::Escape($wantedVersion) + '\.\d+)"'
            )
            if ($pyMatch.Success) { $script:TargetPythonName = $pyMatch.Groups[1].Value }
        }
        if ($script:TargetPythonName) {
            $registryPlan = Join-Path $PSScriptRoot 'bt_site_registry.py'
            & $registryPythonPlan $registryPlan --db $siteDbPlan --site 'financial-api' --python-name $script:TargetPythonName --check 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) { W-Ok "面板 Python 元数据已对齐: $($script:TargetPythonName)" }
            else { $script:AutoTodos += "对齐 financial-api 面板 python_name=$($script:TargetPythonName)（保留启动命令和 project_config 其他字段）" }
        }
    } catch { W-Info "Python 元数据盘点跳过: $($_.Exception.Message)" }
}
$pgSvc = Get-Service $pgSvcName -ErrorAction SilentlyContinue
$pgReady = $false
if ($pgSvc -and $pgSvc.Status -eq 'Running' -and (Test-Path "$pgBin\bin\psql.exe")) {
    $env:PGPASSWORD = $Cfg['PG_PASSWORD']
    $ver = & "$pgBin\bin\psql.exe" -U postgres -h 127.0.0.1 -p 5432 -d postgres -tAc 'SELECT version();' 2>$null
    if ($ver -match 'PostgreSQL 1[5-9]') { $pgReady = $true; W-Ok "PG 已就位: $($ver.Trim())" }
}
if (-not $pgReady -and -not $SkipPG) {
    if ($pgSvc) {
        $script:AutoTodos += "面板 PG$PGVersion 服务启动 + postgres 密码对齐 + root/$($Cfg['POSTGRES_DB']) 初始化 + 管理器接管"
    } else {
        W-Manual "PostgreSQL管理器安装 PostgreSQL $PgPanelVer（面板 UI → PostgreSQL管理器 → 安装，bt.cn 仓库 $osVer 白名单放行 $PgPanelVer）——装完重跑 -Apply"
    }
}
# 2026-12-08：fin_mt5_* 表族由 api alembic 建表，bootstrap 不再手工建表。
# 部署顺序：api 部署（alembic upgrade head 建表）→ 桥/采集器启动。

# ── 4. 汇总 ──
Write-Host ''
Write-Host '═══ 汇总 ═══' -ForegroundColor Cyan
if ($script:ManualTodos.Count) {
    Write-Host "【人工待办】（面板 UI 依赖，请按序完成）：" -ForegroundColor Magenta
    $i = 1; $script:ManualTodos | ForEach-Object { Write-Host ("  {0}. {1}" -f $i, $_); $i++ }
}
if ($script:AutoTodos.Count) {
    Write-Host "【将自动执行】（bootstrap -Apply，幂等可重跑）：" -ForegroundColor Cyan
    $i = 1; $script:AutoTodos | ForEach-Object { Write-Host ("  {0}. {1}" -f $i, $_); $i++ }
}
if (-not $script:ManualTodos.Count -and -not $script:AutoTodos.Count) {
    Write-Host '✅ 全部就位，无需任何操作 —— 可直接用 baota-win 通道部署。' -ForegroundColor Green
    exit 0
}
if ($Mode -eq 'Plan') {
    Write-Host "`n当前为 Plan 模式（只检查未改动）。人工项完成后执行：" -ForegroundColor Yellow
    Write-Host '  powershell -ExecutionPolicy Bypass -File C:\deploy\scripts\ops\bootstrap-winvm.ps1 -Apply' -ForegroundColor Yellow
    if ($script:ManualTodos.Count) { exit 1 } else { exit 0 }
}

# ════════════════ Apply 模式 ════════════════
if ($script:ManualTodos.Count) {
    Write-Host "`n[ERR] 存在人工待办（见上），先完成再 -Apply。" -ForegroundColor Red
    exit 1
}
if (-not $adapter) { Write-Host '[ERR] 面板适配器不可用，无法执行 Apply。' -ForegroundColor Red; exit 1 }

Write-Host ''
Write-Host '── Apply：站点 ──' -ForegroundColor Cyan
function Set-EnvKey([string]$Key, [string]$Value) {
    # ★UTF8 读写：env 含中文注释，ASCII 写会毁掉全部中文（2026-12-08 实证）
    [IO.File]::WriteAllText($EnvFile,
        ((Get-Content $EnvFile -Raw -Encoding UTF8) -replace ('(?m)^' + [regex]::Escape($Key) + '=.*$'), "$Key=$Value"),
        (New-Object Text.UTF8Encoding $false))
}
if (-not $siteReady) {
    if ($adapter.SiteAdd -eq 'site/add_site') {
        # ★不带 version：新面板可能先建记录后验 PHP 版本并返回 500（记录其实已建），
        #   因此无论响应如何都必须 Resolve-SiteId 回查；「域名已存在」= 半成功，接管。
        $webDomains = @($siteName)
        if ($domain -and $domain -ne $siteName) { $webDomains += $domain }
        $r = Invoke-Bt 'site/add_site' @{ title = $siteName; domains = ($webDomains | ConvertTo-Json -Compress); port = '80'; path = $siteRoot; type_id = '0'; ps = 'financial-web' }
    } else {
        $r = Invoke-Bt 'site/AddSite' @{ webname = ('{"domain":"' + $siteName + ':80","domainlist":[]}'); path = $siteRoot; type_id = '0'; version = '00' }
    }
    # ★2026-12-08：新面板先建记录后验 PHP 版本，可能返回 500「不支持的 PHP 版本: 」
    #   但站点记录和 vhost 已落盘——API 响应失败时必须回查站点，不能盲目 exit 1。
    $resolved = Resolve-SiteId $siteName
    if (($r -is [string] -and ($r -match '"status":true' -or $r -match '域名已存在')) -or $resolved) {
        if ($resolved) {
            Set-EnvKey 'BT_SITE_ID' $resolved
            Write-Host "  [OK] 站点已就位（id=$resolved，BT_SITE_ID 已回填）" -ForegroundColor Green
        } elseif ($r -match '域名已存在') {
            Write-Host '  [OK] 站点已存在（此前半成功，直接接管）' -ForegroundColor Green
        } else {
            Write-Host '  [OK] 站点已创建' -ForegroundColor Green
        }
    } else {
        Write-Host "  [ERR] 站点创建失败且回查不到: $($r | ConvertTo-Json -Compress)" -ForegroundColor Red; exit 1
    }
}

# admin 独立条目仅用于面板内区分项目；前端 base=/admin/，正式 URL 仍是主站 /admin/。
if (-not $adminSiteId) {
    if ($adapter.SiteAdd -eq 'site/add_site') {
        $r = Invoke-Bt 'site/add_site' @{ title = $adminSiteName; domains = "[`"$adminSiteName`"]"; port = '80'; path = $adminRoot; type_id = '0'; ps = 'financial-admin' }
    } else {
        $r = Invoke-Bt 'site/AddSite' @{ webname = ('{"domain":"' + $adminSiteName + ':80","domainlist":[]}'); path = $adminRoot; type_id = '0'; version = '00' }
    }
    $adminSiteId = Resolve-SiteId $adminSiteName
    if (-not $adminSiteId) { Write-Host "[ERR] admin 站点创建失败且回查不到: $($r | ConvertTo-Json -Compress)" -ForegroundColor Red; exit 1 }
    Write-Host "  [OK] admin 独立静态项目已创建（id=$adminSiteId）" -ForegroundColor Green
}

Write-Host '── Apply：面板站点登记（域名/备注）──' -ForegroundColor Cyan
$registryPy = Join-Path $PSScriptRoot 'bt_site_registry.py'
$siteDb = Join-Path $btRoot 'panel\data\db\site.db'
$registryPython = if ($WinPython -and (Test-Path $WinPython)) { $WinPython } else { 'python' }
$webRegistryDomains = @($domain)
if ($Cfg['SERVER_IP'] -and $Cfg['SERVER_IP'] -ne '127.0.0.1') { $webRegistryDomains += $Cfg['SERVER_IP'] }
foreach ($entry in @(
    @{ name = $siteName; domains = $webRegistryDomains; ps = 'financial-web' },
    @{ name = $adminSiteName; domains = @(); ps = 'financial-admin' }
)) {
    $regArgs = @($registryPy, '--db', $siteDb, '--site', $entry.name, '--ps', $entry.ps, '--project-type', 'html', '--backup')
    if ($entry.name -eq $siteName) { $regArgs += @('--migrate-from-site', 'default.com') }
    foreach ($entryDomain in @($entry.domains | Where-Object { $_ })) { $regArgs += @('--domain', $entryDomain) }
    & $registryPython @regArgs
    if ($LASTEXITCODE -ne 0) { Write-Host "[ERR] 面板站点登记失败：$($entry.name)" -ForegroundColor Red; exit 1 }
}

Write-Host '── Apply：nginx 槽位 ──' -ForegroundColor Cyan
# 每次 Apply 写相同内容虽幂等，但会无谓重启 Nginx；仅在有站点/槽位/域名漂移时执行。
$nginxTodo = @($script:AutoTodos | Where-Object { $_ -match 'nginx|server_name|PHP handler|公网 IP' }).Count -gt 0
if (-not $nginxTodo) {
    Write-Host '  [OK] Nginx 槽位与域名无漂移，跳过重载' -ForegroundColor Green
} else {
foreach ($d in "$confRoot\proxy\$siteName", "$confRoot\rewrite\$siteName") {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}
$apiConf = @'
location /api/
{
    proxy_pass http://127.0.0.1:5001;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_read_timeout 300s;
    proxy_send_timeout 300s;
}
'@
$spaConf = @'
# financial-web Vue history 路由：/ea-dashboard、/resources 等必须回退 index.html。
# /api/ 与 /admin/ 分别由 proxy/、rewrite/ 中更具体的前缀 location 处理。
location / {
    try_files $uri $uri/ /index.html;
}
'@
Set-Content "$confRoot\rewrite\$siteName\spa.conf" -Value ($spaConf -replace '`n', "`r`n") -Encoding ASCII
$adminConf = @'
location /admin/
{
    alias __ADMIN_ROOT__/;
    index index.html;
    try_files $uri $uri/ /admin/index.html;
}
'@
$adminRootNg = $adminRoot -replace '\\', '/'
$adminConf = $adminConf.Replace('__ADMIN_ROOT__', $adminRootNg)
Set-Content "$confRoot\proxy\$siteName\api.conf" -Value ($apiConf -replace '`n', "`r`n") -Encoding ASCII
Set-Content "$confRoot\rewrite\$siteName\admin.conf" -Value ($adminConf -replace '`n', "`r`n") -Encoding ASCII

# 纯静态站点不加载 PHP handler（面板 phpVersion=00 仍会 include php/00.conf）。
function Disable-StaticPhpInclude([string]$VhostPath) {
    if (-not (Test-Path $VhostPath)) { return }
    $raw = Get-Content $VhostPath -Raw -Encoding UTF8
    $updated = [regex]::Replace($raw, '(?m)^(\s*)include\s+php/00\.conf\s*;\s*$', '$1# PHP disabled for static SPA: include php/00.conf;')
    if ($updated -ne $raw) {
        Copy-Item $VhostPath ($VhostPath + '.bak-static-' + (Get-Date -Format yyyyMMdd-HHmmss)) -Force
        [IO.File]::WriteAllText($VhostPath, $updated, (New-Object Text.UTF8Encoding $false))
        Write-Host "  [OK] 已移除静态站点 PHP handler: $(Split-Path $VhostPath -Leaf)" -ForegroundColor Green
    }
}
function Set-NginxServerNames([string]$VhostPath, [string[]]$Names) {
    if (-not (Test-Path $VhostPath)) { Write-Host "  [WARN] vhost 不存在: $VhostPath" -ForegroundColor Yellow; return }
    $raw = Get-Content $VhostPath -Raw -Encoding UTF8
    $value = ($Names | Where-Object { $_ } | Select-Object -Unique) -join ' '
    $updated = [regex]::Replace($raw, '(?m)^\s*server_name\s+[^;]+;', "    server_name $value;")
    if ($updated -ne $raw) {
        Copy-Item $VhostPath ($VhostPath + '.bak-domain-' + (Get-Date -Format yyyyMMdd-HHmmss)) -Force
        [IO.File]::WriteAllText($VhostPath, $updated, (New-Object Text.UTF8Encoding $false))
        Write-Host "  [OK] server_name = $value" -ForegroundColor Green
    }
}
$webNames = @($siteName)
if ($domain -and $domain -ne $siteName) { $webNames += $domain }
if ($Cfg['SERVER_IP'] -and $Cfg['SERVER_IP'] -ne '127.0.0.1') { $webNames += $Cfg['SERVER_IP'] }
$vhostDir = Join-Path $confRoot 'vhost'
Set-NginxServerNames (Join-Path $vhostDir "$siteName.conf") $webNames
Disable-StaticPhpInclude (Join-Path $vhostDir "$siteName.conf")
Set-NginxServerNames (Join-Path $vhostDir "$adminSiteName.conf") @($adminSiteName)
Disable-StaticPhpInclude (Join-Path $vhostDir "$adminSiteName.conf")
# Python 项目 vhost 同样不应残留 PHP handler；实际 API 流量走 C 端 /api/ 反代。
Disable-StaticPhpInclude (Join-Path $vhostDir 'financial-api.conf')

# admin 独立站点自身也提供 /admin/；根路径仅跳转到正确 base。
$adminRewriteDir = Join-Path $confRoot "rewrite\$adminSiteName"
if (-not (Test-Path $adminRewriteDir)) { New-Item -ItemType Directory -Path $adminRewriteDir -Force | Out-Null }
$adminStandalone = $adminConf + @'

location = / {
    return 302 /admin/;
}
'@
Set-Content (Join-Path $adminRewriteDir 'admin-spa.conf') -Value ($adminStandalone -replace '`n', "`r`n") -Encoding ASCII

$t = & "$btRoot\nginx\nginx.exe" -p "$btRoot\nginx\" -t 2>&1
if ($LASTEXITCODE -eq 0) { Restart-Service nginx -Force; Write-Host '  [OK] 槽位写入 + nginx 重启' -ForegroundColor Green }
else { Write-Host "  [ERR] nginx 配置测试失败: $($t -join ' ')" -ForegroundColor Red; exit 1 }
}

Write-Host '── Apply：Python 项目元数据 ──' -ForegroundColor Cyan
if ($script:TargetPythonName -and (Test-Path $siteDb) -and (Test-Path $registryPy)) {
    & $registryPython $registryPy --db $siteDb --site 'financial-api' --python-name $script:TargetPythonName --backup
    if ($LASTEXITCODE -ne 0) { Write-Host '[ERR] Python 展示元数据更新失败' -ForegroundColor Red; exit 1 }
}

Write-Host '── Apply：Python 项目承载壳 ──' -ForegroundColor Cyan
if (-not (Get-Service $svcName -ErrorAction SilentlyContinue)) {
    $pkgRoot = "$ProjectBase\financial\financial-api\package\package"
    if (-not (Test-Path $pkgRoot)) { New-Item -ItemType Directory -Path $pkgRoot -Force | Out-Null }
    if (-not (Test-Path "$pkgRoot\.venv\Scripts\python.exe") -and (Test-Path $WinPython)) {
        & $WinPython -m venv "$pkgRoot\.venv"
        Write-Host '  [OK] 裸 venv 已建（系统 CPython；★面板 Python 环境管理器全是 PyPy，勿用作基座）' -ForegroundColor Green
    }
    $envList = Invoke-Bt 'python/get_python_list' @{}
    $pyName = 'python_3.12.15'
    try { $first = ($envList | ConvertFrom-Json) | Select-Object -First 1; if ($first -and $first.name) { $pyName = $first.name } } catch { }
    $r = Invoke-Bt 'python/create_python_project' @{
        python_name = $pyName; name = 'financial-api'
        path = $pkgRoot; port = '5001'; python_version = ($pyName -replace '^python_', '')
        command = '.venv\Scripts\python.exe -c "import time;time.sleep(3600)"'
        ps = 'financial-api backend'
    }
    if ($r -is [string] -and $r -match '"status":true') {
        Write-Host '  [OK] Python 项目已注册（占位命令；api 首次部署后 set_python_site 换真实命令）' -ForegroundColor Green
    } else {
        Write-Host "  [ERR] Python 项目注册失败: $($r | ConvertTo-Json -Compress)" -ForegroundColor Red
        Write-Host '  兜底：面板 UI → 网站 → Python项目 → 添加Python项目（名 financial-api，路径上面 pkgRoot，端口 5001，占位命令同上）' -ForegroundColor Yellow
        exit 1
    }
}

Write-Host "── Apply：PostgreSQL $PGVersion（面板原生）──" -ForegroundColor Cyan
$pgExe = "$pgBin\bin\psql.exe"
$pgDataDir = "$pgBin\data"
$pgDeferred = $false

# postgres 角色密码对齐：面板安装的 superpassword 是面板随机生成的（未知）。
# 做法：pg_hba 回环行临时 trust → ALTER USER postgres → 还原 pg_hba
# （Administrator 权限下确定性可行；还原后面板默认即为 scram，无需另行加固）
function Set-PgPostgresPassword([string]$Bin, [string]$DataDir, [string]$Password) {
    $hba = Join-Path $DataDir 'pg_hba.conf'
    $orig = Get-Content $hba -Raw
    $mod = $orig -replace '(?m)^(host\s+all\s+all\s+127\.0\.0\.1/32\s+)\S+', '$1trust' -replace '(?m)^(host\s+all\s+all\s+::1/128\s+)\S+', '$1trust'
    [IO.File]::WriteAllText($hba, $mod)
    & "$Bin\bin\pg_ctl.exe" reload -D $DataDir 2>$null | Out-Null
    Start-Sleep -Seconds 2
    & "$Bin\bin\psql.exe" -U postgres -h 127.0.0.1 -p 5432 -d postgres -c "ALTER USER postgres PASSWORD '$Password';" 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        [IO.File]::WriteAllText($hba, $orig)
        Write-Host '  [ERR] ALTER USER postgres 失败（pg_hba 已还原）' -ForegroundColor Red; exit 1
    }
    [IO.File]::WriteAllText($hba, $orig)
    & "$Bin\bin\pg_ctl.exe" reload -D $DataDir 2>$null | Out-Null
    Write-Host '  [OK] postgres 密码已对齐 env PG_PASSWORD（pg_hba 已还原）' -ForegroundColor Green
}

if (-not $pgReady -and -not $SkipPG) {
    if (-not $pgSvc) {
        Write-Host "  [ERR] 面板尚未安装 PG —— 面板 UI → PostgreSQL管理器 → 安装 PostgreSQL $PgPanelVer，装完重跑 -Apply 完成接管" -ForegroundColor Red
        $pgDeferred = $true
    } else {
        schtasks /delete /tn pgstart /f 2>$null | Out-Null
        schtasks /create /tn pgstart /tr "net start $pgSvcName" /sc once /st 23:59 /ru Administrator /it /rl highest /f | Out-Null
        schtasks /run /tn pgstart | Out-Null
        $waited = 0
        while ((Get-Service $pgSvcName -ErrorAction SilentlyContinue).Status -ne 'Running' -and $waited -lt 120) {
            Start-Sleep -Seconds 5; $waited += 5
        }
        schtasks /delete /tn pgstart /f 2>$null | Out-Null
        if ((Get-Service $pgSvcName -ErrorAction SilentlyContinue).Status -ne 'Running') {
            Write-Host "  [ERR] $pgSvcName 未启动（面板 PG 管理器日志 / 事件查看器）" -ForegroundColor Red; exit 1
        }
        Write-Host "  [OK] $pgSvcName RUNNING" -ForegroundColor Green
    }
}
if (-not $SkipPG -and -not $pgDeferred) {
    Set-PgPostgresPassword $pgBin $pgDataDir $Cfg['PG_PASSWORD']
    $env:PGPASSWORD = $Cfg['PG_PASSWORD']
    & $pgExe -U postgres -h 127.0.0.1 -p 5432 -d postgres -c "DO `$$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='root') THEN CREATE ROLE root LOGIN SUPERUSER PASSWORD '$($Cfg['PG_PASSWORD'])'; END IF; END `$$;" 2>$null | Out-Null
    $dbExists = & $pgExe -U postgres -h 127.0.0.1 -p 5432 -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname='$($Cfg['POSTGRES_DB'])'" 2>$null
    if ($dbExists -ne '1') { & $pgExe -U postgres -h 127.0.0.1 -p 5432 -d postgres -c "CREATE DATABASE $($Cfg['POSTGRES_DB']) OWNER root;" 2>$null | Out-Null }
    Set-Content (Join-Path $btRoot 'pgsql\version.pl') -Value $PGVersion -Encoding ASCII -NoNewline
    $pgManagerConfig = Join-Path $btRoot 'panel\plugin\pgsql_manager\config.json'
    if (Test-Path (Split-Path $pgManagerConfig -Parent)) {
        ('{"password": "' + $Cfg['PG_PASSWORD'] + '"}') | Set-Content $pgManagerConfig -Encoding ASCII
    }
    Write-Host '  [OK] root 角色 / 库 / 面板管理器接管（version.pl）' -ForegroundColor Green
    Write-Host '  [i] postgres/root 密码已统一为 env PG_PASSWORD；pg_hba 默认仅回环+内网，对外暴露前须改 scram 并收紧' -ForegroundColor Yellow
}

Write-Host '── Apply：fin_mt5_* 表族 ──' -ForegroundColor Cyan
Write-Host '  [i] 2026-12-08 起由 api alembic（app/db/mt5_ddl.py）建表，bootstrap 不再手工 init_tables.sql。' -ForegroundColor DarkCyan

Write-Host ''
Write-Host '✅ bootstrap Apply 完成。接下来（开发机）：' -ForegroundColor Green
Write-Host '  ① pack.ps1 <组件> → scp 包到 C:/deploy/dist/packages/'
Write-Host '  ② ssh winvm "powershell -File C:/deploy/scripts/deploy-win-baota.ps1 <组件> -Target server-baota-win -Yes"'
Write-Host '  ③ api 首次部署后：python/set_python_site 换真实 uvicorn 命令 → -RestartOnly'
Write-Host '  ④ alembic upgrade head 会自动建 fin_mt5_* 九张表，无需先部署 mt5-bridge'
