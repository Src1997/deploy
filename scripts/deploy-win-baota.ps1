#requires -version 5.1
<#
.SYNOPSIS
    deploy-win-baota.ps1 - Windows 目标机部署执行器（baota-win 通道，宝塔化）

.DESCRIPTION
    win 通道（deploy-win.ps1，NSSM 托管）2026-11-25 退役后的唯一 Windows 通道。
    与 deploy-win.ps1 同契约（CHANNEL-CONTRACT.md 16 动词，同名 PowerShell 函数），
    差异仅在「谁来托管进程/站点」：

      nginx 站点/反代   → 宝塔（面板 API 校验；routing 面板所有权，脚本只验证）
      python hosting=service → 宝塔 Python 项目 = 原生 Windows 服务
                               python_site_<id>（wrapper: <BtSoft>\python_site\<id>\service.exe），
                               重启/状态直接操作该服务（与面板操作语义等价，2026-11-25 实证）
      python hosting=user-session → 用户会话后台进程（MT5 IPC，同 win 通道）；
                               由宝塔计划任务「MT5桥守护」每 5 分钟 curl 9199/health 兜底
      NSSM              → 已全部退役（零依赖，env 无 NSSM_EXE 键）

    布局约定（与 Linux 侧一致）：
      PROJECT_BASE\<deployPath>\package\   ← PKG_DIR（app-package 模式代码层）
      PKG_DIR\.venv                        ← Python 虚拟环境
      PKG_DIR\.env                         ← 由 .env.example 模板渲染（include_env 白名单）

.EXAMPLE
    .\deploy-win-baota.ps1 financial-api -Target server-baota-win -Yes   # 部署
    .\deploy-win-baota.ps1 financial-web financial-admin -Target server-baota-win -Yes
    .\deploy-win-baota.ps1 mt5-bridge -Target server-baota-win -NoRestart
    .\deploy-win-baota.ps1 -Status                                       # 服务状态
    .\deploy-win-baota.ps1 financial-api -Logs financial-api -Mode 50    # 日志（宝塔项目日志）
    .\deploy-win-baota.ps1 financial-api -Rollback                       # 交互回滚
    .\deploy-win-baota.ps1 financial-api -RollbackTo 20261125-120000     # 回滚到指定备份
    .\deploy-win-baota.ps1 -List                                         # 列出组件
    .\deploy-win-baota.ps1 -History                                      # 部署历史

.NOTES
    - 重启宝塔 Python 项目服务需要管理员权限（ssh 进 winvm 即 Administrator，天然满足）。
    - 并发锁：<PROJECT_BASE>\deploy.win.lock（30s x 2 等待，与 flock 语义等价）。
    - 前置条件（一次性，M0-M3 已落地）：面板 btPanel 运行 + API 密钥配置
      （limit_addr 含 127.0.0.1）；fin.local 站点（env BT_SITE_ID）；
      python_site_<id> 项目已建（面板 → Python项目）。
#>

param(
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
    [string[]]$Components = @(),

    [string]$Target = "",        # deploy.env.<target>（如 server-baota-win）
    [string]$EnvFile = "",       # 直接指定 env 文件（最高优先级）
    [string]$Service = "",       # -Logs 模式的服务名（缺省 = 组件 id）

    [switch]$Yes,                # 非交互：跳过确认
    [switch]$NoRestart,          # 部署但不启动服务
    [switch]$Status,             # 查看服务状态
    [switch]$List,               # 列出可用组件
    [switch]$History,            # 部署历史
    [switch]$Logs,               # 查看日志（配合 -Service / -Mode）
    [string]$LogMode = "50",     # follow / error / N
    [switch]$Rollback,           # 交互回滚
    [string]$RollbackTo = "",    # 回滚到指定时间戳（latest = 最新备份）
    [switch]$RestartOnly,        # 仅重启组件服务（不部署；部署后补配置再拉起的场景）
    [switch]$SkipPreflight       # 跳过宝塔前置校验（应急；默认部署/重启前都校验）
)

$ErrorActionPreference = "Stop"
$ScriptsDir = $PSScriptRoot
$DeployRoot = Split-Path $ScriptsDir -Parent

# ── 共享辅助（日志/编码/Get-Python/Remove-BuildDir）──
. (Join-Path $ScriptsDir '_ps-common.ps1')

# ══════════════════════════════════════════════════════════════════
# 帮助
# ══════════════════════════════════════════════════════════════════
if ($Help -or ($Components.Count -eq 0 -and -not ($Status -or $List -or $History -or $Logs -or $Rollback))) {
    Get-Content $PSCommandPath -TotalCount 52 | Where-Object { $_ -match '^(\.EXAMPLE|\.DESCRIPTION|    |\.SYNOPSIS)' }
    exit 0
}

# ══════════════════════════════════════════════════════════════════
# 环境装载（等价 core/load-deploy-env.sh）
# ══════════════════════════════════════════════════════════════════
$script:Cfg = [ordered]@{}

function Save-DeployEnvValue([string]$Key, [string]$Value) {
    # 仅更新受控 deploy.env 中单个键；不打印值，不重写其他注释/密钥。
    $path = $script:EnvPath
    $raw = Read-TextFile $path
    $pattern = '(?m)^\s*' + [regex]::Escape($Key) + '\s*=.*$'
    if ([regex]::IsMatch($raw, $pattern)) {
        $raw = [regex]::Replace($raw, $pattern, "$Key=$Value", 1)
    } else {
        if (-not $raw.EndsWith("`n")) { $raw += "`n" }
        $raw += "$Key=$Value`n"
    }
    Write-TextFile -Path $path -Value $raw -NoNewline
    $script:Cfg[$Key] = $Value
}

function Ensure-ApiMt5FernetKey([string]$ApiEnvPath) {
    # 与 API 现有 key 保持单一事实源：API 已有值优先；否则使用/生成 deploy.env 值。
    # 任何不一致都 fail loud，绝不轮换已有密文的密钥。
    $deployKey = [string]$script:Cfg['EA_MT5_PASSWORD_FERNET_KEY']
    $apiKey = ''
    if (Test-Path $ApiEnvPath) {
        $apiValues = @{}
        foreach ($line in (Read-TextFile $ApiEnvPath) -split "`r?`n") {
            if ($line -match '^\s*EA_MT5_PASSWORD_FERNET_KEY\s*=\s*(.*)$') {
                $apiKey = $Matches[1].Trim().Trim('"').Trim("'")
            }
        }
    }
    if ($apiKey -and $deployKey -and $apiKey -ne $deployKey) {
        W-Err 'EA_MT5_PASSWORD_FERNET_KEY 在 API .env 与受控 deploy.env 中不一致；禁止自动轮换。'
        W-Info '请人工确认唯一正确密钥（丢失后无法解密 fin_mt5_accounts.password），统一两处后重跑。'
        return $null
    }
    if (-not $apiKey -and $deployKey) { $apiKey = $deployKey }
    if (-not $apiKey) {
        $pythonForKeys = if ($script:WinPython -and (Test-Path $script:WinPython)) { $script:WinPython } else { 'python' }
        $apiKey = (& $pythonForKeys -c 'from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())' 2>$null | Select-Object -Last 1)
        if ($LASTEXITCODE -ne 0 -or $apiKey -notmatch '^[A-Za-z0-9_-]{43}=$') {
            # 新机系统 Python 可能尚未装 cryptography；用 .NET 生成等价的 urlsafe base64 32 字节。
            $bytes = [byte[]]::new(32)
            # RandomNumberGenerator.Fill 仅较新 .NET 提供；Create/GetBytes 兼容 PS5.1。
            $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
            try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
            $apiKey = [Convert]::ToBase64String($bytes).Replace('+', '-').Replace('/', '_')
        }
    }
    if ($apiKey -notmatch '^[A-Za-z0-9_-]{43}=$') {
        W-Err 'EA_MT5_PASSWORD_FERNET_KEY 格式无效（应为 Fernet urlsafe base64 的 44 字符密钥）'
        return $null
    }
    if ($deployKey -ne $apiKey) { Save-DeployEnvValue 'EA_MT5_PASSWORD_FERNET_KEY' $apiKey; W-OK '已将 API 现有 MT5 Fernet 密钥同步到受控 deploy.env（不输出密钥）' }
    return $apiKey
}

function Load-DeployBaotaWinEnv {
    # 搜索链：-EnvFile > $DeployRoot\deploy.env.<target> > .\deploy.env.<target>
    $candidates = @()
    if ($EnvFile) { $candidates += $EnvFile }
    if ($Target) {
        $candidates += (Join-Path $DeployRoot "deploy.env.$Target")
        $candidates += (Join-Path (Get-Location) "deploy.env.$Target")
    } elseif (-not $EnvFile) {
        # 未指定 target：显式拒绝（防静默回落错配置，win 通道双轨事故同根因）
        $envs = Get-ChildItem $DeployRoot -Filter 'deploy.env.*' -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notin @('deploy.env.example') }
        if ($envs) {
            W-Err "检测到环境文件但未指定 -Target，漏带会静默用错配置。"
            W-Info "可用 target: $(($envs | ForEach-Object { $_.Name -replace '^deploy\.env\.', '' }) -join ', ')"
            W-Info "用法: .\deploy-win-baota.ps1 <components> -Target=<target> -Yes"
            exit 2
        }
        $candidates += (Join-Path $DeployRoot 'deploy.env')
    }

    $envPath = $null
    foreach ($c in $candidates) {
        if ($c -and (Test-Path $c)) { $envPath = $c; break }
    }
    if (-not $envPath) {
        W-Err "未找到 deploy.env 配置文件（Target=$Target, EnvFile=$EnvFile）"
        exit 1
    }

    foreach ($line in (Read-TextFile $envPath) -split "`r?`n") {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith('#') -or -not $t.Contains('=')) { continue }
        $k, $v = $t.Split('=', 2)
        $script:Cfg[$k.Trim()] = $v.Trim().Trim('"').Trim("'")
    }

    # baota-win 通道校验
    $chan = $script:Cfg['DEPLOY_CHANNEL']
    if ($chan -ne 'baota-win') {
        W-Err "env 文件 DEPLOY_CHANNEL='$chan' ≠ 'baota-win' —— baota-win 执行器只能跑 baota-win 通道 env。"
        W-Info "env: $envPath"
        exit 1
    }

    # PROJECT_BASE（Windows 路径形态，统一反斜杠）
    $script:ProjectBase = ($script:Cfg['PROJECT_BASE'] -replace '/', '\').TrimEnd('\')
    if (-not $script:ProjectBase) {
        W-Err "env 缺少 PROJECT_BASE（Windows 形态，如 D:/wwwroot/project）"
        exit 1
    }
    $script:EnvPath = $envPath
    W-OK "环境装载: $envPath"
    W-Info "PROJECT_BASE = $script:ProjectBase"
    W-Info "通道         = baota-win（宝塔面板 + 原生服务，NSSM 已退役）"
}

# ══════════════════════════════════════════════════════════════════
# manifest 装载（等价 core/load-projects.sh，消费 config_loader.py JSON）
# ══════════════════════════════════════════════════════════════════
$script:Manifest = $null
$script:CompMap = @{}

function Load-ManifestBaotaWin {
    $loader = Join-Path $ScriptsDir 'core\config_loader.py'
    if (-not (Test-Path $loader)) { W-Err "config_loader.py 不存在: $loader"; exit 1 }

    # 目标机 Python：env WIN_PYTHON 优先 → Get-Python 兜底
    $script:WinPython = $script:Cfg['WIN_PYTHON']
    if ($script:WinPython) {
        $script:WinPython = $script:WinPython -replace '/', '\'
        if (-not (Test-Path $script:WinPython)) {
            W-Warn "WIN_PYTHON 不存在，回落 Get-Python 探测: $script:WinPython"
            $script:WinPython = $null
        }
    }
    if (-not $script:WinPython) { $script:WinPython = Get-Python }

    # config_loader 需要 3.11+（tomllib）
    $verOut = & $script:WinPython -c "import tomllib, sys; print(sys.version_info[0:2])" 2>$null
    if ($LASTEXITCODE -ne 0) {
        W-Err "Python 3.11+ 必需（tomllib），当前不可用: $script:WinPython"
        exit 1
    }

    $jsonOut = & $script:WinPython $loader --format json 2>&1
    if ($LASTEXITCODE -ne 0) { W-Err "config_loader.py 失败: $($jsonOut -join ' ')"; exit 1 }
    $script:Manifest = ($jsonOut | Out-String | ConvertFrom-Json)

    foreach ($p in $script:Manifest.projects) { $script:CompMap[$p.id] = $p }
    W-OK "manifest: $($script:Manifest.projects.Count) 个组件（baota-win 通道消费 kind: $(channel_supported_kinds)）"
}

# ── 组件路径解析（布局与 Linux 侧一致：PKG_DIR = DEPLOY_PATH/package）──
function Get-CompPaths {
    param([Parameter(Mandatory)]$comp)
    $deployPath = ([string]$comp.deployPath) -replace '/', '\'
    $deployDir = Join-Path $script:ProjectBase $deployPath.Trim('\')
    $mode = if ($comp.build.mode) { [string]$comp.build.mode } else { 'app-package' }
    # frontend：deploy_path 即 dist 目录，tar 平铺直放（winvm 实证布局）
    $pkgDir = if ($mode -eq 'source-tar' -or $comp.kind -eq 'frontend') { $deployDir } else { Join-Path $deployDir 'package' }
    return [pscustomobject]@{
        Id = $comp.id; Mode = $mode; Kind = [string]$comp.kind
        DeployDir = $deployDir; PkgDir = $pkgDir
    }
}

# ── 包查找（等价 deploy_kinds.sh：artifactPattern 取最新）──
function Find-Artifact {
    param([Parameter(Mandatory)]$comp)
    $packagesDir = $script:Cfg['PACKAGES_DIR']
    if ($packagesDir) { $packagesDir = $packagesDir -replace '/', '\' }
    if (-not $packagesDir -or -not (Test-Path $packagesDir)) {
        $packagesDir = Join-Path $DeployRoot 'dist\packages'
    }
    $pattern = [string]$comp.build.artifactPattern
    if (-not $pattern) { $pattern = "$($comp.id)-*.tar.gz" }
    if ($pattern -notlike '*`**') {
        $fixed = Join-Path $packagesDir $pattern
        if (Test-Path $fixed) { return Get-Item $fixed }
        W-Err "包不存在: $fixed"
        return $null
    }
    $latest = Get-ChildItem $packagesDir -Filter $pattern -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $latest) {
        W-Err "未找到匹配包: $packagesDir\$pattern（先在本机构建：pack.ps1 $($comp.id)）"
        return $null
    }
    return $latest
}

# ══════════════════════════════════════════════════════════════════
# 宝塔面板 API（签名 request_token = md5(t + md5(token))，双重 md5）
# 2026-11-25 winvm v8.5.2 Go 后端实证：Base=面板端口根路径（不带 admin path）
# ══════════════════════════════════════════════════════════════════

function Get-Md5Hex {
    param([Parameter(Mandatory)][string]$Text)
    $md5 = [System.Security.Cryptography.MD5CryptoServiceProvider]::new()
    ([BitConverter]::ToString($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))) -replace '-', '').ToLower()
}

function Invoke-BtApi {
    param(
        [Parameter(Mandatory)][string]$Path,   # module/action，如 config/get_config
        [hashtable]$Params = @{},
        [int]$TimeoutSec = 15
    )
    $base = ($script:Cfg['BT_PANEL_URL'] -replace '/$', '')
    $token = $script:Cfg['BT_API_TOKEN']
    if (-not $base -or -not $token) {
        throw "env 缺少 BT_PANEL_URL / BT_API_TOKEN"
    }
    $t = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds().ToString()
    $params['request_time'] = $t
    $params['request_token'] = Get-Md5Hex ($t + (Get-Md5Hex $token))

    $body = ($params.GetEnumerator() | ForEach-Object {
        "$([System.Uri]::EscapeDataString($_.Key))=$([System.Uri]::EscapeDataString([string]$_.Value))"
    }) -join '&'
    $resp = Invoke-WebRequest -Uri "$base/$Path" -Method Post -Body $body `
        -ContentType 'application/x-www-form-urlencoded' -TimeoutSec $TimeoutSec -UseBasicParsing
    return ($resp.Content | ConvertFrom-Json)
}

# ── 宝塔 Python 项目服务名（原生 Windows 服务，wrapper service.exe）──
function Get-BtSoftRoot {
    # 面板可装任意盘/任意目录。优先级：env BT_SOFT_ROOT → nginx conf 反推 →
    # btPanel 服务路径反推 → 各固定磁盘 \BtSoft → 系统盘默认值。
    if ($script:BtSoftRoot) { return $script:BtSoftRoot }
    $script:BtSoftRoot = Resolve-BtSoftRoot -ConfiguredRoot $script:Cfg['BT_SOFT_ROOT'] `
        -NginxConf $script:Cfg['BT_NGINX_CONF']
    return $script:BtSoftRoot
}

function Get-PyServiceName {
    param([Parameter(Mandatory)][string]$CompId)
    # 显式映射优先（BT_PY_SERVICE_MAP=id=服务名,id=服务名），缺省 = 前缀 + id
    $map = $script:Cfg['BT_PY_SERVICE_MAP']
    if ($map) {
        foreach ($pair in ($map -split ',')) {
            $k, $v = $pair.Split('=', 2)
            if ($k.Trim() -eq $CompId -and $v) { return $v.Trim() }
        }
    }
    $prefix = $script:Cfg['BT_PY_SERVICE_PREFIX']
    if (-not $prefix) { $prefix = 'python_site_' }
    return "$prefix$CompId"
}

# ══════════════════════════════════════════════════════════════════
# 版本探测与适配器表（2026-12-08 需求对齐 R1：OS × 宝塔版本前置感知）
# 探测基于「能力路由探针」而非版本字符串——同一适配器覆盖一族面板构建；
# 矩阵外组合 → fail loud 停止部署，不做静默猜测。
# 新面板版本进来：加一个 adapter 条目 + 能力探针分支即可。
# ══════════════════════════════════════════════════════════════════

function Get-TargetOsVersion {
    # Windows Server 2019/2022/2025 → 年份；其他 → 'unknown'
    try {
        $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        if ([string]$cv.ProductName -match 'Windows\s+Server\s+(\d{4})') { return $Matches[1] }
        return 'unknown'
    } catch { return 'unknown' }
}

function Test-BtRoute([string]$Path) {
    # 路由存在性探针：HTTP 404 = 不存在；412/500/200 = 存在
    try {
        Invoke-BtApi -Path $Path -Params @{ __probe__ = '1' } | Out-Null
        return $true
    } catch {
        $resp = $_.Exception.Response
        if ($resp) { return ([int]$resp.StatusCode -ne 404) }
        return $false
    }
}

$script:AdapterRegistry = @{
    'modern-go' = @{
        Desc         = '宝塔 8.x 新 Go 后端（Server 2022/2025 实证，2026-12 机）'
        SiteAddRoute = 'site/add_site'     # 建站契约: title/domains/port/path（bootstrap 用）
        PyEnvAllPypy = $true               # Python环境管理器全是 PyPy → venv 基座必须系统 CPython
        PgStoreMax   = '11.9'              # 2022/2025 面板 PG 上限（2019 白名单可到 15.1）
    }
    'legacy-go' = @{
        Desc         = '宝塔 8.5.2 旧 Go 后端（Server 2019/2022 实证，2025-11 机）'
        SiteAddRoute = 'site/AddSite'      # 建站契约: webname json
        PyEnvAllPypy = $false
        PgStoreMax   = 'none'              # 8.5.2 旧面板未验证 PG 白名单口径
    }
}

function Resolve-BtAdapter {
    # 返回适配器 id；只有签名请求得到可解析的成功响应才视为面板可达。
    # 不以 config/get_config 单独判活：不同面板构建的配置路由可能不同。
    $apiOk = $false
    try {
        $config = Invoke-BtApi -Path 'config/get_config'
        if ($null -ne $config) { $apiOk = $true }
    } catch { }
    if (-not $apiOk) {
        try {
            $probe = Invoke-BtApi -Path 'site/add_site' -Params @{ __probe__ = '1' }
            # 412/参数错误也说明签名、路由和控制器均正常。
            if ($null -ne $probe) { $apiOk = $true }
        } catch {
            $resp = $_.Exception.Response
            if (-not $resp -or [int]$resp.StatusCode -eq 404) { return 'unreachable' }
            # 412/500 等 HTTP 错误由 Test-BtRoute 继续用于代际识别。
            $apiOk = $true
        }
    }
    if (-not $apiOk) { return 'unreachable' }
    if (Test-BtRoute 'site/add_site') { return 'modern-go' }
    if (Test-BtRoute 'site/AddSite') { return 'legacy-go' }
    return 'unknown'
}

# ── 前置校验：面板 API 可达 + fin.local 站点 + python 项目登记 ──
function Assert-BtPreflight {
    param([string[]]$CompIds = @())
    if ($SkipPreflight) { W-Warn "跳过宝塔前置校验 (-SkipPreflight)"; return $true }
    try {
        W-Step "宝塔前置校验（OS/面板版本感知 + API / 站点 / Python 项目）"
        # ── R1 版本感知（2026-12-08）：OS × 面板 → 适配器，矩阵外 fail loud ──
        $osVer = Get-TargetOsVersion
        W-Info "目标机 OS : Windows Server $osVer"
        if ($osVer -notin @('2019', '2022', '2025')) { W-Warn "OS 版本 '$osVer' 不在已验证矩阵（2019/2022/2025），继续但风险自担" }
        $adapterId = Resolve-BtAdapter
        if ($adapterId -eq 'unreachable') { throw '面板 API 不可达（config/get_config 探测失败）' }
        if (-not $script:AdapterRegistry.ContainsKey($adapterId)) {
            W-Err "未识别的面板 API 形态（适配器表无 '$adapterId'）——停止部署，不做静默猜测"
            W-Info "已支持适配器: $($script:AdapterRegistry.Keys -join ', ')"
            W-Info "面板刚升级？先跑 scripts\ops\bootstrap-winvm.ps1 -Plan 核对能力路由，再为适配器表补条目"
            return $false
        }
        $script:BtAdapter = $script:AdapterRegistry[$adapterId]
        W-OK "面板适配器: $adapterId —— $($script:BtAdapter.Desc)"
        $null = Invoke-BtApi -Path 'config/get_config'
        W-OK "面板 API 可达: $($script:Cfg['BT_PANEL_URL'])"

        # 站点校验（root 应落在 PROJECT_BASE 下的 dist 目录）
        $siteId = $script:Cfg['BT_SITE_ID']
        if ($siteId) {
            $site = Invoke-BtApi -Path 'site/get_site_info' -Params @{ siteid = $siteId }
            $siteRoot = ([string]$site.fullPath -replace '/', '\')
            W-OK "站点 #$siteId '$($site.name)' root = $siteRoot"
            if (-not $siteRoot.StartsWith($script:ProjectBase, [System.StringComparison]::OrdinalIgnoreCase)) {
                W-Warn "站点 root 不在 PROJECT_BASE 下（前端 dist 与站点根可能脱节）"
            }
        }

        # python 组件 → service：登记 + 服务存在；user-session：计划任务/bat/
        # config.ini 端口一致性（D4 2026-11-25 评审：此前 user-session 零校验）
        foreach ($id in $CompIds) {
            $comp = $script:CompMap[$id]
            if (-not $comp -or $comp.kind -ne 'python') { continue }
            $hosting = if ($comp.process.hosting) { [string]$comp.process.hosting } else { 'service' }
            if ($hosting -ne 'service') {
                # ── D4：user-session 组件预检 ──
                $pathsUs = Get-CompPaths $comp
                $envKey = $id.ToUpperInvariant().Replace('-', '_')
                $taskName = $script:Cfg["WIN_TASK_$envKey"]
                if (-not $taskName) { $taskName = $id }
                # ★PS5.1 + $ErrorActionPreference='Stop'：schtasks 查询不存在的任务会把
                #   stderr 当 NativeCommandError 抛出（"系统找不到指定的文件"），
                #   必须 try/catch 兜住，否则首次部署 user-session 组件必挂（2026-12-08 实证）
                try { $task = schtasks /query /tn $taskName 2>&1 } catch { $task = $null }
                if ($LASTEXITCODE -ne 0 -or -not $task) {
                    W-Warn "user-session 组件 $id：计划任务 '$taskName' 不存在（守护拉起链路断裂？首次部署属正常）"
                } else {
                    W-OK "user-session 组件 $id：计划任务 '$taskName' 在位"
                }
                $batFile = $null
                if ($comp.process.cmdWin) {
                    $firstSeg = ([string]$comp.process.cmdWin).Split(' ', 2)[0] -replace '/', '\'
                    if ($firstSeg -like '*.bat' -or $firstSeg -like '*.cmd') {
                        $batFile = if ([System.IO.Path]::IsPathRooted($firstSeg)) { $firstSeg } else { Join-Path $pathsUs.PkgDir $firstSeg }
                    }
                }
                if ($batFile) {
                    if (Test-Path $batFile) { W-OK "user-session 组件 $id：启动脚本在位 ($batFile)" }
                    else { W-Warn "user-session 组件 $id：启动脚本缺失 ($batFile)——机器资产被清？（部署器已保护 *.bat，检查手工删除）" }
                }
                $cfgIni = Join-Path $pathsUs.PkgDir 'config\config.ini'
                if (Test-Path $cfgIni) {
                    $iniPort = $null
                    foreach ($line in (Read-TextFile $cfgIni) -split "`n") {
                        if ($line -match '^\s*port\s*=\s*(\d+)\s*$') { $iniPort = $Matches[1]; break }
                    }
                    $wantPort = [string]$comp.process.port
                    if ($iniPort -and $iniPort -ne $wantPort) {
                        W-Warn "user-session 组件 $id：config.ini port=$iniPort 与 project.toml port=$wantPort 不一致（健康门/守护会指向错误端口）"
                    } else {
                        W-OK "user-session 组件 $id：config.ini 端口一致 ($iniPort)"
                    }
                } else {
                    W-Warn "user-session 组件 $id：config\config.ini 不存在（首次部署属正常，部署后需手工放置）"
                }
                continue
            }
            $svc = Get-PyServiceName -CompId $id
            $reg = Join-Path (Join-Path (Get-BtSoftRoot) 'python_site') "$id\service.json"
            if (-not (Test-Path $reg)) {
                W-Err "宝塔 Python 项目未登记: $reg（请先在面板创建 Python 项目，名 = $id）"
                return $false
            }
            if (-not (Get-Service -Name $svc -ErrorAction SilentlyContinue)) {
                W-Err "Windows 服务不存在: $svc（python 项目 $id 未创建或服务名被改）"
                return $false
            }
            W-OK "Python 项目就位: $id → 服务 $svc"
        }

        # ── 状态门（2026-12-08：部署/升级前强制体检，防"带病部署"）──
        # 1) 磁盘：部署目录所在盘剩余 < 2GB 直接拒绝（venv/pip/备份都可能写满盘）
        $projectRoot = [System.IO.Path]::GetPathRoot($script:ProjectBase)
        $projectDrive = [System.IO.DriveInfo]::new($projectRoot)
        if ($projectDrive.IsReady -and ($projectDrive.AvailableFreeSpace / 1GB) -lt 2) {
            W-Err ("磁盘 {0} 剩余 {1:N1} GB < 2GB —— 拒绝部署（先清理 backup/logs）" -f $projectDrive.Name, ($projectDrive.AvailableFreeSpace / 1GB))
            return $false
        }
        # 2) Python 基座 3.11+（tomllib 依赖；面板 PyPy 不算）
        if ($script:WinPython) {
            & $script:WinPython -c 'import tomllib' 2>$null
            if ($LASTEXITCODE -ne 0) {
                W-Err "系统 Python 非 3.11+（tomllib 不可用）——先修 env WIN_PYTHON 再部署"
                return $false
            }
        }
        # 3) PG 状态（python 组件都要写库/迁移）：服务 Running + 版本 15+
        #    服务名/路径 env 驱动（2019 面板原生 = postgresql-x64-15 + pgsql\15）
        $pyIds = @($CompIds | Where-Object { $script:CompMap[$_].kind -eq 'python' })
        if ($pyIds) {
            $pgSvcName = if ($script:Cfg['PG_SERVICE_NAME']) { $script:Cfg['PG_SERVICE_NAME'] } else { 'postgresql-x64-16' }
            $pgRoot = if ($script:Cfg['PG_ROOT']) { ($script:Cfg['PG_ROOT'] -replace '/', '\') } else { Join-Path (Get-BtSoftRoot) 'pgsql\16' }
            $pgSvc = Get-Service $pgSvcName -ErrorAction SilentlyContinue
            if (-not $pgSvc -or $pgSvc.Status -ne 'Running') {
                W-Err "PG 服务 $pgSvcName 未运行 —— 迁移/写库必败，先修复 PG（bootstrap -Apply）"
                return $false
            }
            $pgUser = if ($script:Cfg['PG_USER']) { $script:Cfg['PG_USER'] } else { 'postgres' }
            $previousPgPassword = $env:PGPASSWORD
            $previousPgConnectTimeout = $env:PGCONNECT_TIMEOUT
            if ($script:Cfg['PG_PASSWORD']) { $env:PGPASSWORD = $script:Cfg['PG_PASSWORD'] }
            $env:PGCONNECT_TIMEOUT = '5'
            try {
                $pv = & (Join-Path $pgRoot 'bin\psql.exe') -w -U $pgUser -h 127.0.0.1 -p 5432 -d postgres -tAc 'SELECT version();' 2>$null
                $pgExit = $LASTEXITCODE
            } finally {
                $env:PGPASSWORD = $previousPgPassword
                $env:PGCONNECT_TIMEOUT = $previousPgConnectTimeout
            }
            if ($pgExit -ne 0 -or $pv -notmatch 'PostgreSQL (?:1[5-9]|[2-9]\d)') {
                W-Err "PG 版本/连接不满足（需 15+，用户 $pgUser，实测: $($pv.Trim())）——检查 PG_ROOT/PG_USER/PG_PASSWORD"
                return $false
            }
            W-OK ("状态门：PG 运行中（$pgUser），{0}" -f ($pv.Trim()))
        }
        # 4) 当前已部署版本盘点（升级路径可见 from → 包内 VERSION）
        foreach ($id in $CompIds) {
            $paths = Get-CompPaths $script:CompMap[$id]
            $vf = Join-Path $paths.PkgDir 'VERSION'
            $cur = if (Test-Path $vf) { ((Get-Content $vf -Raw) -replace '\s+', ' ').Trim() } else { '（未部署）' }
            W-Info "当前版本 $id : $cur"
        }
        return $true
    } catch {
        W-Err "宝塔前置校验失败: $($_.Exception.Message)"
        W-Info "检查：面板服务 btPanel 运行？BT_PANEL_URL/BT_API_TOKEN 正确？API 密钥 limit_addr 含 127.0.0.1？"
        W-Info "★重装面板后 API 密钥会变：读目标机 $(Join-Path (Get-BtSoftRoot) 'panel\config\api.json') 的 token 回填 env BT_API_TOKEN；"
        W-Info "★或直接跑新机初始化 scripts\ops\bootstrap-winvm.ps1（自动读取并回填密钥）"
        return $false
    }
}

# ══════════════════════════════════════════════════════════════════
# baota-win 通道 16 动词（契约：CHANNEL-CONTRACT.md §3，与 bash 通道同名）
# ══════════════════════════════════════════════════════════════════

function channel_name { "baota-win（宝塔面板托管站点/Python 项目 + MT5 user-session）" }
function channel_supported_kinds { "python frontend" }
function channel_wants_host_venv { "1" }

function channel_routing_sync {
    # baota-win 路由层 = 宝塔站点 + proxy/rewrite 槽位（面板所有权）。
    # 部署期校验而非改写：站点存在（Assert-BtPreflight）+ /api/ 反代槽位文件在位。
    $siteId = $script:Cfg['BT_SITE_ID']
    $confRoot = $script:Cfg['BT_NGINX_CONF']
    if (-not $siteId -or -not $confRoot) {
        W-Warn "env 缺 BT_SITE_ID / BT_NGINX_CONF，routing_sync 跳过校验"
        return $true
    }
    $missing = @()
    foreach ($slot in @('proxy', 'rewrite')) {
        $slotDir = Join-Path $confRoot "$slot\fin.local"
        if (-not (Test-Path $slotDir)) { $missing += $slotDir }
    }
    $apiConf = Join-Path $confRoot 'proxy\fin.local\api.conf'
    if (-not (Test-Path $apiConf)) { $missing += "$apiConf（/api/ 反代）" }
    if ($missing.Count -gt 0) {
        W-Warn "路由槽位缺失: $($missing -join '; ')（M1 落地物被移除？在面板恢复反代配置）"
        return $false
    }
    W-OK "路由槽位校验通过: proxy/rewrite/fin.local + api.conf"
    return $true
}

function channel_frontend_prepare {
    param([string]$Id)
    $comp = $script:CompMap[$Id]
    if (-not $comp -or $comp.kind -ne 'frontend') { return "" }
    $paths = Get-CompPaths $comp
    # 站点根目录 = frontend deploy_dir（M1 落地：fin.local root 指向 financial-web/dist），
    # 管理后台 = nginx 槽位 alias，无需面板建站动作
    return $paths.DeployDir
}
function channel_frontend_preserve { param([string]$Id, [string]$Target) return $true }   # baota-win 无通道资产（.user.ini 语义归 nginx 槽位）
function channel_frontend_restore  { param([string]$Id, [string]$Target) return $true }
function channel_frontend_finalize { param([string]$Id, [string]$Target)
    W-Info "$Id 路由收口归面板（站点/反代槽位静态配置），单组件收口无动作"
    return $true
}
function channel_java_install      { W-Err "baota-win 通道不支持 java kind"; return $false }
function channel_java_restart      { W-Err "baota-win 通道不支持 java kind"; return $false }

# ── cmd_win 解析：首段 = 可执行（相对路径一律相对 PKG_DIR）──
function Resolve-CmdWin {
    param([Parameter(Mandatory)][string]$CmdWin, [Parameter(Mandatory)][string]$PkgDir)
    $cmd = $CmdWin -replace '/', '\'
    $parts = $cmd.Split(' ', 2)
    $exe = $parts[0]
    if (-not [System.IO.Path]::IsPathRooted($exe)) { $exe = Join-Path $PkgDir $exe }
    $args = if ($parts.Count -gt 1) { $parts[1] } else { '' }
    return [pscustomobject]@{ Exe = $exe; Args = $args }
}

# ── hosting=user-session：用户会话后台进程（MT5 IPC 形态，同 win 通道）──
function Start-UserSessionProc {
    param([Parameter(Mandatory)][string]$Svc, [Parameter(Mandatory)][string]$PkgDir,
          [Parameter(Mandatory)][string]$CmdWin)
    $logsDir = Join-Path $PkgDir 'logs'
    if (-not (Test-Path $logsDir)) { New-Item -ItemType Directory -Path $logsDir -Force | Out-Null }
    $parsed = Resolve-CmdWin -CmdWin $CmdWin -PkgDir $PkgDir
    if (-not (Test-Path $parsed.Exe)) {
        W-Err "启动可执行不存在: $($parsed.Exe)（cmd_win=$CmdWin）"
        return $false
    }

    $outLog = Join-Path $logsDir "$Svc.out.log"
    $errLog = Join-Path $logsDir "$Svc.err.log"
    $pidFile = Join-Path $logsDir "$Svc.pid"

    # 旧进程清理（PID 文件存活 → 先停，防双实例抢端口）
    Stop-UserSessionProc -Svc $Svc -PkgDir $PkgDir | Out-Null

    W-Step "启动用户会话进程: $Svc"
    W-Info "exe : $($parsed.Exe)"
    W-Info "args: $($parsed.Args)"
    $p = Start-Process -FilePath $parsed.Exe -ArgumentList $parsed.Args `
        -WorkingDirectory $PkgDir -WindowStyle Hidden `
        -RedirectStandardOutput $outLog -RedirectStandardError $errLog `
        -PassThru
    if (-not $p -or $p.HasExited) {
        W-Err "进程启动失败（exit=$($p.ExitCode)）—— 查看 $errLog"
        return $false
    }
    Write-TextFile -Path $pidFile -Value "$($p.Id)"
    Start-Sleep -Seconds 2
    $alive = [bool](Get-Process -Id $p.Id -ErrorAction SilentlyContinue)
    if ($alive) {
        W-OK "$Svc PID=$($p.Id) 运行中（日志: $outLog；宝塔计划任务「MT5桥守护」5 分钟兜底）"
        return $true
    }
    W-Err "$Svc 启动后 2s 内退出 —— 查看 $errLog"
    return $false
}

function Stop-UserSessionProc {
    param([Parameter(Mandatory)][string]$Svc, [Parameter(Mandatory)][string]$PkgDir, [string]$Port)
    $pidFile = Join-Path (Join-Path $PkgDir 'logs') "$Svc.pid"
    if (Test-Path $pidFile) {
        $procId = [int](Read-TextFile $pidFile).Trim()
        $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
        if ($proc) {
            Stop-Process -Id $procId -Force -Confirm:$false
            W-Info "已停止 $Svc (PID=$procId)"
        }
        Remove-BuildFile $pidFile
    }
    # D5（2026-11-27 实际事故）：pidfile 过期时（守护 bat 拉起的进程不回写 pidfile），
    # 旧实例不会被停掉 → 新实例绑不上端口静默退出 → 健康门误验旧进程 → 部署空转。
    # 且该形态进程命令行多为相对路径（.venv\Scripts\python.exe svc_entry.py debug），
    # 无法按 package 路径匹配——监听端口是唯一可靠特征，复用 D2 孤儿清理。
    if ($Port) { Stop-PortOrphans -Port $Port }
    return $true
}

# D2（2026-11-25 评审）：孤儿监听进程清理——service wrapper 异常退出路径可能
# 留下孤儿 uvicorn 占住端口（如 5001），新实例绑不上端口、健康门必败。
# stop 之后端口仍被监听 = 孤儿，强制结束。
function Stop-PortOrphans {
    param([Parameter(Mandatory)][string]$Port)
    if (-not $Port) { return }
    $listeners = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    foreach ($c in $listeners) {
        $proc = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
        if (-not $proc) { continue }
        W-Warn "端口 $Port 仍被进程占用 (PID=$($proc.Id) $($proc.ProcessName)) —— 按孤儿进程强制结束（D2）"
        Stop-Process -Id $proc.Id -Force -Confirm:$false -ErrorAction SilentlyContinue
    }
}

# ── hosting=service：宝塔 Python 项目 = 原生 Windows 服务 python_site_<id> ──
function Assert-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        W-Err "重启宝塔 Python 项目服务（LocalSystem）需要管理员权限——请以管理员运行后重试。"
        return $false
    }
    return $true
}

function channel_python_install {
    param([string]$Id, [string]$PkgDir)
    $comp = $script:CompMap[$Id]
    $hosting = if ($comp.process.hosting) { [string]$comp.process.hosting } else { 'service' }

    if ($hosting -eq 'user-session') {
        # user-session：安装 = 记录意图（启动动作在 restart），无需系统级注册；
        # 守护由宝塔计划任务「MT5桥守护」承担
        W-OK "$Id 托管形态 = user-session（用户会话后台进程，MT5 IPC 兼容；宝塔计划任务守护）"
        return $true
    }

    # service 形态：宝塔 Python 项目（原生 Windows 服务），登记必须已存在
    $svc = Get-PyServiceName -CompId $Id
    $reg = Join-Path (Join-Path (Get-BtSoftRoot) 'python_site') "$Id\service.json"
    if (-not (Test-Path $reg)) {
        W-Err "宝塔 Python 项目未登记: $reg"
        W-Info "请在面板 → Python项目 创建项目（名 = $Id，项目路径 = $PkgDir，"
        W-Info "启动文件/命令与 TOML process.cmd_win 一致），再重跑部署。"
        return $false
    }
    if (-not (Get-Service -Name $svc -ErrorAction SilentlyContinue)) {
        W-Err "Windows 服务不存在: $svc（项目 $id 登记文件在但服务缺失，面板内重启一次项目即可重建）"
        return $false
    }
    # 服务登记后代码层由本部署器同步（包解压 → PKG_DIR），venv 也由部署器管理；
    # service.json 的 shell 命令指向 PKG_DIR\.venv，无需在此改写
    W-OK "$Id 托管形态 = 宝塔 Python 项目（服务 $svc，登记文件在位）"
    return $true
}

function Set-BtPythonProjectCommand {
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$PkgDir)

    $comp = $script:CompMap[$Id]
    $cmdWin = [string]$comp.process.cmdWin
    if (-not $cmdWin) {
        W-Err "组件 $Id 未配置 process.cmd_win，无法同步宝塔启动命令"
        return $false
    }
    $cmdWin = $cmdWin -replace '/', '\'
    $reg = Join-Path (Join-Path (Get-BtSoftRoot) 'python_site') "$Id\service.json"
    if (-not (Test-Path $reg)) {
        W-Err "宝塔 Python 项目登记不存在: $reg"
        return $false
    }

    try {
        $json = Read-TextFile $reg | ConvertFrom-Json
        $changed = $json.shell -ne $cmdWin
        $json.shell = $cmdWin
        if (-not $json.envs) { $json.envs = @() }
        $dirEntry = "DIR=$PkgDir"
        $dirFound = $false
        for ($i = 0; $i -lt @($json.envs).Count; $i++) {
            if ([string]$json.envs[$i] -match '^DIR=') {
                $json.envs[$i] = $dirEntry
                $dirFound = $true
            }
        }
        if (-not $dirFound) { $json.envs = @($json.envs) + $dirEntry }
        if ($changed -or -not $dirFound) {
            $content = $json | ConvertTo-Json -Depth 8
            [IO.File]::WriteAllText($reg, $content, (New-Object Text.UTF8Encoding $false))
            W-OK "宝塔启动命令已同步: $Id → $cmdWin"
        } else {
            W-Info "宝塔启动命令已是目标值: $Id"
        }
        return $true
    } catch {
        W-Err "同步 service.json 失败: $reg —— $($_.Exception.Message)"
        return $false
    }
}

function channel_python_restart {
    param([string]$Id)
    $comp = $script:CompMap[$Id]
    $hosting = if ($comp.process.hosting) { [string]$comp.process.hosting } else { 'service' }
    $paths = Get-CompPaths $comp
    $cmdWin = [string]$comp.process.cmdWin; if (-not $cmdWin) { $cmdWin = [string]$comp.process.cmd }

    # D1（2026-11-25 评审）：-NoRestart 也要停旧进程（user-session 形态）——
    # 守护/计划任务拉起时发现旧进程仍在（schtasks "已在运行"），新代码永远
    # 不会被执行（2026-11-25 实际发生）。service 形态无守护拉起，维持跳过。
    if ($NoRestart) {
        if ($hosting -eq 'user-session') {
            $port0 = [string]$comp.process.port
            Stop-UserSessionProc -Svc $Id -PkgDir $paths.PkgDir -Port $port0 | Out-Null
            W-Warn "-NoRestart：已停旧进程（user-session）——等待守护/计划任务拉起新版本"
        } else {
            W-Warn "跳过重启 (-NoRestart)"
        }
        return $true
    }

    # 端口竞态防护：stop 后轮询确认资源释放再 start
    $port = [string]$comp.process.port

    if ($hosting -eq 'user-session') {
        Stop-UserSessionProc -Svc $Id -PkgDir $paths.PkgDir -Port $port | Out-Null
        if ($port -and (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) {
            W-Warn "端口 $port 仍被占用，等待释放..."
            for ($i = 0; $i -lt 10; $i++) {
                Start-Sleep -Seconds 1
                if (-not (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) { break }
            }
        }
        # 机器专属包装脚本负责注入 uploader token/Redis 密码等不进包的环境变量。
        # 配置后由计划任务以交互用户运行，避免 SSH SYSTEM 会话无法使用 MT5 IPC。
        $runner = $script:Cfg["WIN_RUNNER_$($Id.ToUpperInvariant().Replace('-', '_'))"]
        if ($runner -and (Test-Path $runner)) {
            $taskName = $script:Cfg["WIN_TASK_$($Id.ToUpperInvariant().Replace('-', '_'))"]
            if ($taskName) {
                & schtasks.exe /end /tn $taskName 2>$null | Out-Null
                & schtasks.exe /run /tn $taskName | Out-Null
            } else {
                Start-Process -FilePath 'powershell.exe' `
                    -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $runner) `
                    -WindowStyle Hidden
            }
            for ($i = 0; $i -lt 30; $i++) {
                Start-Sleep -Seconds 1
                if (-not $port -or (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) {
                    W-OK "$Id 已通过机器包装脚本启动: $runner"
                    return $true
                }
            }
            W-Err "包装脚本执行后端口 $port 未监听: $runner"
            return $false
        }
        return (Start-UserSessionProc -Svc $Id -PkgDir $paths.PkgDir -CmdWin $cmdWin)
    }

    # service 形态：重启宝塔 Python 项目服务（stop → 孤儿清理 → start）。
    # D2：不再用 Restart-Service（stop+start 原子封装）——wrapper 异常退出路径
    # 会留孤儿 uvicorn 占端口，必须显式在 stop 后清理再 start。
    $svc = Get-PyServiceName -CompId $Id
    if (-not (Assert-Admin)) { return $false }
    if (-not (Set-BtPythonProjectCommand -Id $Id -PkgDir $paths.PkgDir)) { return $false }
    W-Step "重启宝塔 Python 项目服务: $svc"
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        # Stop-Service 在部分 wrapper 上会无限等待 SCM；改为 sc.exe 请求停止
        # + 有界轮询，超时后按端口清理孤儿，保证部署不会永久持锁。
        & sc.exe stop $svc | Out-Null
        for ($i = 0; $i -lt 20; $i++) {
            $svcState = Get-Service -Name $svc -ErrorAction SilentlyContinue
            if (-not $svcState -or $svcState.Status -eq 'Stopped') { break }
            Start-Sleep -Milliseconds 500
        }
        $svcState = Get-Service -Name $svc -ErrorAction SilentlyContinue
        if ($svcState -and $svcState.Status -ne 'Stopped') {
            W-Warn "服务 10s 内未停止（当前 $($svcState.Status)）——继续清理端口并强制启动"
        }
    } catch {
        W-Warn "停止服务异常（可能未运行）: $($_.Exception.Message)"
    }
    Start-Sleep -Seconds 1
    if ($port) { Stop-PortOrphans -Port $port }
    try {
        & sc.exe start $svc | Out-Null
        $startOk = $false
        for ($i = 0; $i -lt 20; $i++) {
            $svcState = Get-Service -Name $svc -ErrorAction SilentlyContinue
            if ($svcState -and $svcState.Status -eq 'Running') { $startOk = $true; break }
            Start-Sleep -Milliseconds 500
        }
        if (-not $startOk) { throw "服务在 10s 内未进入 Running" }
    } catch {
        $ErrorActionPreference = $prev
        W-Err "服务启动失败: $svc —— 查看宝塔项目日志（-Logs $Id）"
        return $false
    }
    $ErrorActionPreference = $prev
    Start-Sleep -Seconds 2
    # D6（2026-11-27 实际事故）：宝塔服务 stop/start 会连带杀掉同 package venv 的
    # arq worker（BaoTa 按进程树/venv 清理）——worker 守护任务最长 5 分钟才兜底，
    # 期间 /health/detailed 因 arq 心跳缺失 degraded。部署收尾立即触发一次
    # worker 守护（幂等：进程存活则 no-op），消除该 degraded 窗口。
    $workerGuard = Join-Path $ScriptsDir 'win-worker-guard.ps1'
    if (Test-Path $workerGuard) {
        # 2026-12-21 事故修复：禁止在 ssh 部署会话内用
        #   & powershell -File $workerGuard | Out-Null
        # 同步调用——guard 用 Start-Process 拉起的长命 arq 会继承当前 stdout/stderr
        # 管道句柄，部署器永久阻塞在管道 EOF 等待（实测 17min CPU 0、远端脚本不返回、
        # 审计行不写）；且 worker 挂在 ssh 登录会话作业上，会话进程被清理时连带死亡。
        # 正确触发通道（均已在 serverA-win 实测）：
        #   1) 计划任务 financial-workers-guard（Task Scheduler 托管，会话隔离，
        #      与 win-worker-guard.ps1 头部"Always trigger via schtasks"约定一致）；
        #   2) 任务缺失时幂等注册（SYSTEM/每 5 分钟，免密）；
        #   3) 注册失败再用 WMI Win32_Process.Create 在 session 0 分离启动兜底。
        try {
            # w4（2026-11-27）：守护带部署窗口豁免（90s 内有包文件写入则跳过）。
            # 收尾触发时包复制已完成，写入 nowait 标记让守护本轮豁免 mtime 检查
            # （守护脚本消费后即删除），否则刚解压完的包会被误判为 mid-deploy。
            New-Item -ItemType File -Path (Join-Path $ScriptsDir 'worker-guard.nowait') -Force | Out-Null

            $guardTaskName = 'financial-workers-guard'
            $taskExists = $false
            try {
                $null = & schtasks.exe /query /tn $guardTaskName 2>&1
                if ($LASTEXITCODE -eq 0) { $taskExists = $true }
            } catch { $taskExists = $false }

            if (-not $taskExists) {
                # schtasks /tr 内嵌引号需用 \" 转义；标准部署路径无空格时不加引号。
                $guardFileArg = if ($workerGuard -match '\s') { '\"' + $workerGuard + '\"' } else { $workerGuard }
                $guardTaskRun = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File $guardFileArg"
                & schtasks.exe /create /tn $guardTaskName /tr $guardTaskRun /sc minute /mo 5 /ru SYSTEM /f 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    $taskExists = $true
                    W-Info "已注册 worker 守护计划任务 $guardTaskName（SYSTEM，每 5 分钟）"
                } else {
                    W-Warn "worker 守护计划任务注册失败（改用 WMI 分离启动兜底，不影响部署）"
                }
            }

            if ($taskExists) {
                & schtasks.exe /run /tn $guardTaskName 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    W-Info "worker 守护已通过计划任务 $guardTaskName 触发（arq/streaming 存活检查 + 按需拉起）"
                } else {
                    W-Warn "worker 守护计划任务触发失败（不影响部署）"
                }
            } else {
                $wmiCmd = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "' + $workerGuard + '"'
                $wmi = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
                    CommandLine      = $wmiCmd
                    CurrentDirectory = $ScriptsDir
                }
                if ($wmi.ReturnValue -eq 0) {
                    W-Info "worker 守护已通过 WMI 分离触发（pid=$($wmi.ProcessId)，独立于 ssh 会话）"
                } else {
                    W-Warn "worker 守护 WMI 分离启动返回码 $($wmi.ReturnValue)（不影响部署）"
                }
            }
        } catch {
            W-Warn "worker 守护触发失败（不影响部署）: $($_.Exception.Message)"
        }
    }
    return (channel_service_running -Svc $Id)
}

function channel_service_running {
    param([Parameter(Mandatory)][string]$Svc)
    # 1) PID 文件（user-session 形态）；PID 死亡（如进程被守护任务重新拉起，
    #    PID 文件过期）→ 不直接判停，继续走服务/端口兜底
    foreach ($comp in $script:Manifest.projects) {
        if ($comp.kind -ne 'python') { continue }
        $paths = Get-CompPaths $comp
        $pidFile = Join-Path (Join-Path $paths.PkgDir 'logs') "$Svc.pid"
        if (Test-Path $pidFile) {
            $procId = [int](Read-TextFile $pidFile).Trim()
            if (Get-Process -Id $procId -ErrorAction SilentlyContinue) { return $true }
        }
    }
    # 2) Windows 服务：原名或宝塔 Python 项目名（python_site_<id>）
    $svcObj = Get-Service -Name $Svc -ErrorAction SilentlyContinue
    if ($svcObj) { return ($svcObj.Status -eq 'Running') }
    $pySvc = Get-PyServiceName -CompId $Svc
    if ($pySvc -ne $Svc) {
        $svcObj = Get-Service -Name $pySvc -ErrorAction SilentlyContinue
        if ($svcObj) { return ($svcObj.Status -eq 'Running') }
    }
    # 3) user-session 兜底：无 PID 文件（由 schtasks/守护拉起，如 MT5 桥）→
    #    按组件 process.port 探监听（有监听即视为运行中）
    foreach ($comp in $script:Manifest.projects) {
        if ($comp.kind -ne 'python' -or $svc -ne $comp.id) { continue }
        $hosting = if ($comp.process.hosting) { [string]$comp.process.hosting } else { 'service' }
        $port = [string]$comp.process.port
        if ($hosting -eq 'user-session' -and $port) {
            return [bool](Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)
        }
    }
    return $false
}

function channel_service_restart {
    param([Parameter(Mandatory)][string]$Svc)
    foreach ($comp in $script:Manifest.projects) {
        if ($comp.kind -ne 'python') { continue }
        $svcs = @($comp.id) + @($comp.companions | ForEach-Object { $_.name })
        if ($svcs -contains $Svc) {
            if ($Svc -eq $comp.id) { return (channel_python_restart -Id $comp.id) }
            # companion：user-session 形态独立重启（同 win 通道）
            $paths = Get-CompPaths $comp
            $c = $comp.companions | Where-Object { $_.name -eq $Svc } | Select-Object -First 1
            if ($c -and $c.cmd) {
                $cmdWin = $c.cmd -replace '/', '\'
                return (Start-UserSessionProc -Svc $Svc -PkgDir $paths.PkgDir -CmdWin $cmdWin)
            }
            W-Err "companion $Svc 无 cmd 声明，无法独立重启"
            return $false
        }
    }
    W-Err "未知服务: $Svc"
    return $false
}

function channel_status {
    Write-Host ""
    Write-Host ("  {0,-26} {1,-10} {2}" -f "SERVICE", "STATUS", "HEALTH") -ForegroundColor White
    W-HR
    foreach ($comp in $script:Manifest.projects) {
        if ($comp.kind -ne 'python' -or -not $comp.enabled) { continue }
        # ★只列本机有部署痕迹的组件（PKG_DIR 存在）——跨平台 manifest 全量加载，
        #   Linux 组件在本机列出会全是假 STOPPED（2026-11-16 试点实证）
        $paths0 = Get-CompPaths $comp
        if (-not (Test-Path $paths0.PkgDir)) { continue }
        $svcs = @($comp.id) + @($comp.companions | ForEach-Object { $_.name })
        foreach ($svc in $svcs) {
            $running = channel_service_running -Svc $svc
            $status = if ($running) { "RUNNING" } else { "STOPPED" }
            $color = if ($running) { "Green" } else { "Red" }
            $health = "-"
            $hurl = [string]$comp.healthUrl
            if ($hurl -and $svcs[0] -eq $svc) {
                $code = & curl.exe -sf --max-time 5 -o NUL -w "%{http_code}" $hurl 2>$null
                $health = if ($code) { $code } else { "FAIL" }
            }
            Write-Host ("  {0,-26} " -f $svc) -NoNewline
            Write-Host ("{0,-10}" -f $status) -ForegroundColor $color -NoNewline
            Write-Host (" {0}" -f $health)
        }
    }
    Write-Host ""
}

function channel_logs {
    param([Parameter(Mandatory)][string]$Svc, [string]$Mode = "50")
    # 日志定位：service 形态 → 宝塔项目日志优先（<BtSoft>\python_site\<id>\logs）；
    # user-session → PKG logs\<svc>.out.log
    $outLog = $null; $errLog = $null

    # 宝塔 Python 项目日志（wrapper service.exe 输出，2026-11-25 实证路径）
    $btLogDir = Join-Path (Join-Path (Get-BtSoftRoot) 'python_site') "$Svc\logs"
    if (Test-Path $btLogDir) {
        $outLog = Join-Path $btLogDir 'service.log'
        $errLog = Join-Path $btLogDir 'error.log'
    }
    if (-not $outLog) {
        foreach ($comp in $script:Manifest.projects) {
            if ($comp.kind -ne 'python') { continue }
            $paths = Get-CompPaths $comp
            $o = Join-Path (Join-Path $paths.PkgDir 'logs') "$Svc.out.log"
            if (Test-Path $o) { $outLog = $o; $errLog = Join-Path (Join-Path $paths.PkgDir 'logs') "$Svc.err.log"; break }
        }
    }
    if (-not $outLog) {
        W-Err "未找到 $Svc 的日志（$(Join-Path (Join-Path (Get-BtSoftRoot) 'python_site') "$Svc\logs") 或 PKG logs\<svc>.out.log）"
        return $false
    }
    switch ($Mode) {
        'follow' {
            W-Banner "实时日志: $Svc（Ctrl+C 退出）"
            Get-Content $outLog -Tail 20 -Wait
        }
        'error' {
            W-Banner "ERROR 日志: $Svc"
            foreach ($f in @($outLog, $errLog)) {
                if ($f -and (Test-Path $f)) {
                    Select-String -Path $f -Pattern 'error|traceback|exception' -SimpleMatch:$false |
                        Select-Object -Last 30 | ForEach-Object { $_.Line }
                }
            }
        }
        default {
            W-Banner "最近 $Mode 行: $Svc"
            foreach ($f in @($outLog, $errLog)) {
                if ($f -and (Test-Path $f)) {
                    W-Info "-- $f"
                    Get-Content $f -Tail ([int]$Mode)
                }
            }
        }
    }
    return $true
}

# ── 动词断言（等价 registry.sh fail-fast）──
function Assert-ChannelVerbs {
    $required = @(
        'channel_name', 'channel_supported_kinds', 'channel_wants_host_venv',
        'channel_routing_sync',
        'channel_frontend_prepare', 'channel_frontend_preserve',
        'channel_frontend_restore', 'channel_frontend_finalize',
        'channel_python_install', 'channel_python_restart',
        'channel_java_install', 'channel_java_restart',
        'channel_service_running', 'channel_service_restart',
        'channel_status', 'channel_logs'
    )
    $missing = @($required | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) })
    if ($missing.Count -gt 0) {
        W-Err "baota-win 通道缺少统一动词: $($missing -join ' ')（契约: CHANNEL-CONTRACT.md）"
        exit 1
    }
    W-OK "通道: baota-win（$(channel_name)）| 支持 kind: $(channel_supported_kinds) | 16 动词断言通过"
}

# ══════════════════════════════════════════════════════════════════
# 并发锁（等价 flock 语义）
# ══════════════════════════════════════════════════════════════════
function Enter-DeployLock {
    if (-not (Test-Path $script:ProjectBase)) {
        New-Item -ItemType Directory -Path $script:ProjectBase -Force | Out-Null
    }
    $lockPath = Join-Path $script:ProjectBase 'deploy.win.lock'
    $deadline = (Get-Date).AddMinutes(20)
    $attempt = 0
    while ((Get-Date) -lt $deadline) {
        $attempt++
        try {
            $script:LockStream = [System.IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None')
            return $true
        } catch {
            # 新鲜锁一律等待；只有锁龄 >20 分钟且确无其他部署进程时才按残留清理。
            $holders = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
                Where-Object { $_.CommandLine -like '*deploy-win-baota.ps1*' -and $_.ProcessId -ne $PID })
            $lockAgeMin = if (Test-Path $lockPath) { ((Get-Date) - (Get-Item $lockPath).LastWriteTime).TotalMinutes } else { 0 }
            if ($holders.Count -eq 0 -and $lockAgeMin -gt 20) {
                W-Warn ("部署锁无持有者且已残留 {0:N0} 分钟 → 清理后重试" -f $lockAgeMin)
                Remove-Item $lockPath -Force -ErrorAction SilentlyContinue
                Start-Sleep -Seconds 2
            } else {
                $holderText = if ($holders.Count) { $holders.ProcessId -join ',' } else { 'none' }
                W-Warn "部署锁等待中（PID=$holderText, age=$([int]$lockAgeMin)m, attempt=$attempt），15s 后重试..."
                Start-Sleep -Seconds 15
            }
        }
    }
    W-Err "部署锁获取失败: $lockPath（等待超过 20 分钟；确认无部署后可手工删除）"
    return $false
}
function Exit-DeployLock {
    if ($script:LockStream) {
        $script:LockStream.Close(); $script:LockStream = $null
        Remove-BuildFile (Join-Path $script:ProjectBase 'deploy.win.lock')
    }
}

# ══════════════════════════════════════════════════════════════════
# python kind 部署主链路（等价 deploy-python.sh）
# ══════════════════════════════════════════════════════════════════

function Invoke-HealthCheck {
    param([string]$HealthUrl, [int]$Timeout = 5, [int]$Attempts = 3, [int]$DelaySec = 3)
    if (-not $HealthUrl) { return $true }
    for ($i = 1; $i -le $Attempts; $i++) {
        # 不用 curl.exe：SSH/SYSTEM 会话中可能等待 stdin/网络而不返回。
        # HttpWebRequest.Timeout 覆盖连接与响应等待，失败必须有明确结果。
        $code = $null
        try {
            $req = [System.Net.HttpWebRequest]::Create($HealthUrl)
            $req.Method = 'GET'
            $req.Timeout = [int]($Timeout * 1000)
            $req.ReadWriteTimeout = [int]($Timeout * 1000)
            $req.Proxy = $null
            $req.UseDefaultCredentials = $false
            $resp = $req.GetResponse()
            $code = [int]$resp.StatusCode
            $resp.Close()
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
        } catch { }
        if ($code -and $code -ge 200 -and $code -lt 400) {
            W-OK "健康检查通过 ($i/$Attempts): $HealthUrl → $code"
            return $true
        }
        $codeShow = if ($code) { $code } else { '无响应' }
        W-Warn "健康检查失败 ($i/$Attempts): $HealthUrl → $codeShow"
        if ($i -lt $Attempts) { Start-Sleep -Seconds $DelaySec }
    }
    return $false
}

function Invoke-ComponentDeploy {
    param([Parameter(Mandatory)][string]$Id)
    $comp = $script:CompMap[$Id]
    if (-not $comp) { W-Err "未知组件: $Id"; return $false }
    switch ($comp.kind) {
        'python'   { return (Invoke-PythonDeploy -Id $Id) }
        'frontend' { return (Invoke-FrontendDeploy -Id $Id) }
        default    { W-Err "baota-win 通道不支持 kind=$($comp.kind)（$Id）"; return $false }
    }
}

# ── frontend kind：找包 → 备份 → 清空 → 平铺解压 → 完整性校验（无服务无健康门）──
function Invoke-FrontendDeploy {
    param([Parameter(Mandatory)][string]$Id)
    $comp = $script:CompMap[$Id]
    $paths = Get-CompPaths $comp
    W-Banner "部署: $Id ($($comp.displayName)) [frontend]"
    W-Info "target_dir : $($paths.DeployDir)"

    # ── 1. 包查找 ──
    $artifact = Find-Artifact $comp
    if (-not $artifact) { return $false }
    W-OK "包: $($artifact.Name) ($('{0:N1} MB' -f ($artifact.Length / 1MB)))"

    # ── 2. 目录准备 + 备份（前端 dist 整体替换，无保留名单）──
    foreach ($d in @($paths.DeployDir, (Join-Path $script:ProjectBase 'backup'))) {
        if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    }
    $maxBackups = if ($script:Cfg['MAX_BACKUPS']) { [int]$script:Cfg['MAX_BACKUPS'] } else { 5 }
    $backupBase = Join-Path $script:ProjectBase 'backup'
    if (Test-Path $paths.DeployDir) {
        $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
        $bakDir = Join-Path (Join-Path $backupBase $Id) $ts
        New-Item -ItemType Directory -Path $bakDir -Force | Out-Null
        W-Step "备份 → $bakDir"
        robocopy $paths.DeployDir $bakDir '/E' '/NFL' '/NDL' '/NJH' '/NJS' '/NC' '/NS' 2>$null | Out-Null
        if ($LASTEXITCODE -ge 8) { W-Err "备份失败（robocopy exit=$LASTEXITCODE），部署中止"; return $false }
        W-OK "备份完成"
        $baks = Get-ChildItem (Join-Path $backupBase $Id) -Directory | Sort-Object Name
        if ($baks.Count -gt $maxBackups) {
            $baks | Select-Object -First ($baks.Count - $maxBackups) | ForEach-Object {
                Remove-BuildDir $_.FullName; W-Info "清理旧备份: $($_.Name)"
            }
        }
    } else {
        W-Info "首次部署（无既有 dist，跳过备份）"
    }

    # ── 3. tar 内文件数（完整性校验基准）──
    $tarFiles = @(& tar -tzf $artifact.FullName 2>$null | Where-Object { $_ -notmatch '/$' }).Count

    # ── 4. 清空 + 平铺解压（tar 内容与 deploy_path 同构，无 package/ 前缀）──
    W-Step "清空 dist + 解压 $($artifact.Name)"
    Get-ChildItem $paths.DeployDir -Force | ForEach-Object {
        if ($_.PSIsContainer) { Remove-BuildDir $_.FullName } else { Remove-BuildFile $_.FullName }
    }
    & tar -xzf $artifact.FullName -C $paths.DeployDir
    if ($LASTEXITCODE -ne 0) { W-Err "解压失败（tar exit=$LASTEXITCODE）"; return $false }

    # ── 5. 完整性校验（对齐 Linux kinds/frontend.sh 的 tar vs extracted 计数）──
    $extracted = @(Get-ChildItem $paths.DeployDir -Recurse -File).Count
    if ($extracted -lt $tarFiles) {
        W-Warn "$Id 解压可能不完整: tar=$tarFiles extracted=$extracted"
    }
    $indexHtml = Test-Path (Join-Path $paths.DeployDir 'index.html')
    if (-not $indexHtml) { W-Err "dist 缺 index.html —— 部署失败"; return $false }

    # baota-win：站点根目录即此 dist（fin.local root 指向 deploy_path），
    # nginx alias+try_files 对子路径 SPA 无需 Linux 侧的自引用 symlink（winvm 实证）。
    # 无 junction 是刻意的——junction 自引用会让 robocopy 备份/清理无限递归。
    # ★审计日志目录自建（2026-12-07 新装机实测：uploads/ 不存在会 DirectoryNotFoundException）
    $auditDir = Join-Path $script:ProjectBase 'uploads'
    if (-not (Test-Path $auditDir)) { New-Item -ItemType Directory -Path $auditDir -Force | Out-Null }
    $auditLine = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | DEPLOY-OK | $Id | $($artifact.Name) | kind=frontend | channel=baota-win"
    [System.IO.File]::AppendAllText((Join-Path $auditDir 'deploy.log'), $auditLine + "`n", $global:PS_UTF8_NO_BOM)
    W-OK "部署完成: $Id（文件数 $extracted）"
    return $true
}

function Invoke-PythonDeploy {
    param([Parameter(Mandatory)][string]$Id)
    $comp = $script:CompMap[$Id]
    $paths = Get-CompPaths $comp
    W-Banner "部署: $Id ($($comp.displayName)) [$($paths.Mode)]"
    W-Info "deploy_dir : $($paths.DeployDir)"
    W-Info "pkg_dir    : $($paths.PkgDir)"

    # ── 1. 包查找 ──
    $artifact = Find-Artifact $comp
    if (-not $artifact) { return $false }
    W-OK "包: $($artifact.Name) ($('{0:N1} MB' -f ($artifact.Length / 1MB)))"

    # 迁移依赖包内 .env；首次部署必须能从工具箱 configs/<id>.env.example 渲染。
    # 提前 fail-loud，避免装完依赖后才在 alembic 处因缺 POSTGRES_PASSWORD 失败。
    $envPath = Join-Path $paths.PkgDir '.env'
    $envTemplate = Join-Path (Join-Path $DeployRoot 'configs') "$Id.env.example"
    $migCmdEarly = [string]$comp.process.migrate
    if ($migCmdEarly -and -not (Test-Path $envPath) -and -not (Test-Path $envTemplate)) {
        W-Err "首次部署缺少 .env 模板: $envTemplate"
        W-Info "请先同步 deploy/assets/$Id.env.example 到远端 configs\\，或人工放置 $envPath"
        return $false
    }

    # ── 2. 目录准备 ──
    foreach ($d in @($paths.DeployDir, (Join-Path $script:ProjectBase 'backup'))) {
        if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    }

    # ── 3. 备份（等价 do_backup：排除 .venv，MAX_BACKUPS 上限）──
    $maxBackups = if ($script:Cfg['MAX_BACKUPS']) { [int]$script:Cfg['MAX_BACKUPS'] } else { 5 }
    $backupBase = Join-Path $script:ProjectBase 'backup'
    if (Test-Path $paths.PkgDir) {
        $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
        $bakDir = Join-Path (Join-Path $backupBase $Id) $ts
        New-Item -ItemType Directory -Path $bakDir -Force | Out-Null
        W-Step "备份 → $bakDir"
        robocopy $paths.PkgDir $bakDir '/E' '/XD' (Join-Path $paths.PkgDir '.venv') `
            '/NFL' '/NDL' '/NJH' '/NJS' '/NC' '/NS' 2>$null | Out-Null
        if ($LASTEXITCODE -ge 8) { W-Err "备份失败（robocopy exit=$LASTEXITCODE），部署中止"; return $false }
        W-OK "备份完成"
        $baks = Get-ChildItem (Join-Path $backupBase $Id) -Directory | Sort-Object Name
        if ($baks.Count -gt $maxBackups) {
            $baks | Select-Object -First ($baks.Count - $maxBackups) | ForEach-Object {
                Remove-BuildDir $_.FullName; W-Info "清理旧备份: $($_.Name)"
            }
        }
    } else {
        W-Info "首次部署（无既有 package/，跳过备份）"
    }

    # ── 4. 清空 PKG_DIR（保留 .env/.venv/logs/data —— KINDS-CONTRACT 铁律 3；
    #       *.bat = 机器资产：schtasks/守护任务的动作目标（如 run_bridge_task.bat），
    #       不在 tar 包里，清掉会让计划任务失效（2026-11-25 实证）；
    #       config\config.ini = 机器调优资产（端口/终端路径/凭据），同样保护）──
    $machineCfg = Join-Path $paths.PkgDir 'config\config.ini'
    $cfgStash = $null
    if (Test-Path $machineCfg) {
        $cfgStash = Join-Path $env:TEMP "deploybaotawin-cfg-$Id.ini"
        Copy-Item $machineCfg $cfgStash -Force
    }
    if (Test-Path $paths.PkgDir) {
        W-Step "清空 pkg_dir（保留 .env .venv logs data *.bat config\config.ini）"
        Get-ChildItem $paths.PkgDir -Force | Where-Object {
            $_.Name -notin @('.env', '.venv', 'logs', 'data') -and $_.Extension -ne '.bat'
        } | ForEach-Object {
            if ($_.PSIsContainer) { Remove-BuildDir $_.FullName } else { Remove-BuildFile $_.FullName }
        }
    } else {
        New-Item -ItemType Directory -Path $paths.PkgDir -Force | Out-Null
    }

    # ── 5. 解压（tar → temp → package/ 内容进 PKG_DIR）──
    W-Step "解压 $($artifact.Name)"
    $tempDir = Join-Path $env:TEMP "deploybaotawin-$Id-$(Get-Date -Format 'yyyyMMddHHmmss')"
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    & tar -xzf $artifact.FullName -C $tempDir
    if ($LASTEXITCODE -ne 0) { W-Err "解压失败（tar exit=$LASTEXITCODE）"; Remove-BuildDir $tempDir; return $false }
    $srcDir = if ($paths.Mode -eq 'app-package') { Join-Path $tempDir 'package' } else { $tempDir }
    if ($paths.Mode -eq 'app-package' -and -not (Test-Path $srcDir)) {
        W-Err "包内缺少 package/ 目录（app-package 模式）"; Remove-BuildDir $tempDir; return $false
    }
    robocopy $srcDir $paths.PkgDir '/E' '/NFL' '/NDL' '/NJH' '/NJS' '/NC' '/NS' 2>$null | Out-Null
    if ($LASTEXITCODE -ge 8) { W-Err "代码同步失败（robocopy exit=$LASTEXITCODE）"; Remove-BuildDir $tempDir; return $false }
    Remove-BuildDir $tempDir
    # 还原机器调优配置（tar 未携带 config\config.ini 时）
    if ($cfgStash -and (Test-Path $cfgStash) -and -not (Test-Path $machineCfg)) {
        New-Item -ItemType Directory -Path (Split-Path $machineCfg -Parent) -Force | Out-Null
        Copy-Item $cfgStash $machineCfg -Force
        Remove-BuildFile $cfgStash
        W-OK "已还原机器配置: config\config.ini"
    }
    W-OK "代码就位"

    # ── 6. .env 渲染（模板存在且 PKG_DIR\.env 不存在时；已存在不覆盖）──
    $apiEnvPath = Join-Path $paths.PkgDir '.env'
    $wasFresh = -not (Test-Path $apiEnvPath)
    $fernetKey = $null
    if ($Id -eq 'financial-api') { $fernetKey = Ensure-ApiMt5FernetKey $apiEnvPath }
    $publicScheme = if ($script:Cfg['PUBLIC_SCHEME']) { $script:Cfg['PUBLIC_SCHEME'] } else { 'https' }
    if ($publicScheme -notin @('http', 'https')) { W-Err "PUBLIC_SCHEME 只能是 http/https，当前=$publicScheme"; return $false }
    $publicDomain = if ($script:Cfg['DOMAIN']) { "${publicScheme}://$($script:Cfg['DOMAIN'])" } else { '' }
    $publicWww = if ($script:Cfg['WWW_DOMAIN']) { "${publicScheme}://$($script:Cfg['WWW_DOMAIN'])" } else { '' }
    $publicIp = if ($script:Cfg['SERVER_IP'] -and $script:Cfg['SERVER_IP'] -ne '127.0.0.1') { "http://$($script:Cfg['SERVER_IP'])" } else { '' }
    $envTemplate = Join-Path (Join-Path $DeployRoot 'configs') "$Id.env.example"
    if ((Test-Path $envTemplate) -and -not (Test-Path $apiEnvPath)) {
        W-Step "渲染 .env（模板: configs\$Id.env.example）"
        $content = Read-TextFile $envTemplate
        $repl = @{
            '__PG_PASSWORD__' = $script:Cfg['PG_PASSWORD']; '__PG_USER__' = $script:Cfg['PG_USER']
            '__REDIS_PASSWORD__' = $script:Cfg['REDIS_PASSWORD']; '__REDIS_HOST__' = $script:Cfg['REDIS_HOST']
            '__AUTH_SECRET_KEY__' = $script:Cfg['AUTH_SECRET_KEY']; '__SERVER_IP__' = $script:Cfg['SERVER_IP']
            '__SMTP_PASSWORD__' = $script:Cfg['SMTP_PASSWORD']; '__DOMAIN__' = $script:Cfg['DOMAIN']
            '__WWW_DOMAIN__' = $script:Cfg['WWW_DOMAIN']; '__APP_NAME__' = $script:Cfg['APP_NAME']
            '__POSTGRES_DB__' = $script:Cfg['POSTGRES_DB']; '__PKG_DIR__' = $paths.PkgDir
            '__PORT__' = $comp.process.port; '__API_PORT__' = $comp.process.port
            '__WEB_PATH__' = $comp.webPath
            '__SEED_ADMIN_PASSWORD__' = $script:Cfg['SEED_ADMIN_PASSWORD']
            '__SEED_DEMO_PASSWORD__' = $script:Cfg['SEED_DEMO_PASSWORD']
            '__EA_MT5_PASSWORD_FERNET_KEY__' = [string]$fernetKey
            '__PUBLIC_ORIGIN_DOMAIN__' = $publicDomain
            '__PUBLIC_ORIGIN_WWW__' = $publicWww
        }
        foreach ($k in $repl.Keys) { $content = $content.Replace($k, [string]$repl[$k]) }
        Write-TextFile -Path $apiEnvPath -Value $content
        W-OK ".env 已生成（已存在的 .env 永不覆盖）"
    }
    if ($Id -eq 'financial-api') {
        if (-not $fernetKey) { return $false }
        $addedEnv = @(Set-EnvMissingKeys -Path $apiEnvPath -Values @{ EA_MT5_PASSWORD_FERNET_KEY = $fernetKey })
        if ($addedEnv.Count) { W-OK "已补齐 API .env 缺失键: $($addedEnv -join ',')" }
        $corsOrigins = @($publicDomain, $publicWww, $publicIp) | Where-Object { $_ }
        if ($corsOrigins.Count -and (Add-EnvListValues -Path $apiEnvPath -Key 'CORS_ORIGINS' -Values $corsOrigins)) {
            W-OK 'CORS_ORIGINS 已追加当前正式域名/IP（保留已有来源）'
        }
    }

    # ── 7. venv + pip（MetaTrader5 等 Windows-only 包在此正常安装）──
    $venvDir = Join-Path $paths.PkgDir '.venv'
    $venvPython = Join-Path $venvDir 'Scripts\python.exe'
    if (-not (Test-Path $venvPython)) {
        W-Step "创建 venv: $venvDir"
        & $script:WinPython -m venv $venvDir
        if ($LASTEXITCODE -ne 0) { W-Err "venv 创建失败"; return $false }
    }
    if (Test-Path (Join-Path $paths.PkgDir 'requirements.txt')) {
        W-Step "pip install -r requirements.txt（腾讯源）"
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        & $venvPython -m pip install -r (Join-Path $paths.PkgDir 'requirements.txt') `
            -i https://mirrors.cloud.tencent.com/pypi/simple --quiet --disable-pip-version-check 2>&1 |
            ForEach-Object { Write-Host "    $_" }
        $ErrorActionPreference = $prev
        if ($LASTEXITCODE -ne 0) { W-Err "pip install 失败"; return $false }
        W-OK "依赖安装完成"
    } elseif (Test-Path (Join-Path $paths.PkgDir 'pyproject.toml')) {
        W-Step "pip install .（pyproject 依赖，腾讯源）"
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        Push-Location $paths.PkgDir
        & $venvPython -m pip install . `
            -i https://mirrors.cloud.tencent.com/pypi/simple --quiet --disable-pip-version-check 2>&1 |
            ForEach-Object { Write-Host "    $_" }
        Pop-Location
        $ErrorActionPreference = $prev
        if ($LASTEXITCODE -ne 0) { W-Err "pip install . 失败"; return $false }
        W-OK "依赖安装完成（pyproject）"
    }

    # ── 7.5 MT5 部署形态（必须在 config.ini 还原/包解压之后执行）──
    if ($Id -eq 'mt5-bridge') {
        $mt5Mode = if ($script:Cfg['MT5_DEPLOY_MODE']) { $script:Cfg['MT5_DEPLOY_MODE'] } else { 'server-db' }
        if ($mt5Mode -eq 'server-db') {
            $configureMt5 = Join-Path $ScriptsDir 'ops\configure-mt5-server-db.ps1'
            if (-not (Test-Path $configureMt5)) { W-Err "缺少 MT5 DB 模式收敛脚本: $configureMt5"; return $false }
            W-Step 'MT5 模式：纯 Windows 服务器 DB 直写（账号入库，uploader 关闭）'
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $configureMt5 `
                -EnvFile $script:EnvPath -PackageDir $paths.PkgDir
            if ($LASTEXITCODE -ne 0) { W-Err "MT5 DB 模式收敛失败 exit=$LASTEXITCODE"; return $false }
        } elseif ($mt5Mode -eq 'local-http') {
            W-Info 'MT5 模式：客户本地 HTTP 采集器（accounts_from_db=false + uploader.enabled=true）；跳过服务器 DB 收敛'
        } else {
            W-Err "MT5_DEPLOY_MODE 无效：$mt5Mode（只允许 server-db / local-http）"
            return $false
        }
    }

    # ── 8. 迁移 + seed ──
    $migCmd = [string]$comp.process.migrate
    if ($migCmd) {
        W-Step "迁移: $migCmd"
        $mParts = $migCmd.Split(' ', 2)
        $mExe = Join-Path $venvDir ("Scripts\" + $mParts[0] + ".exe")
        if (-not (Test-Path $mExe)) { $mExe = Join-Path $venvDir ("Scripts\" + $mParts[0]) }
        if (-not (Test-Path $mExe)) { W-Err "迁移可执行不存在: $mExe"; return $false }
        $mArgs = if ($mParts.Count -gt 1) { $mParts[1] -split ' ' } else { @() }
        Push-Location $paths.PkgDir
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        & $mExe @mArgs 2>&1 | ForEach-Object { Write-Host "    $_" }
        $rc = $LASTEXITCODE
        $ErrorActionPreference = $prev
        Pop-Location
        if ($rc -ne 0) { W-Err "迁移失败（exit=$rc）——部署中止"; return $false }
        W-OK "迁移完成"
    }

    # seed：首次部署（.env 本次新生成）或 deploy.env SEED_ON_DEPLOY=1 时执行；
    # 密码从 deploy.env SEED_*_PASSWORD 注入进程环境（非 debug 模式缺密码 =
    # seed 自身报明确 RuntimeError，可诊断）。
    $seedOnDeploy = $script:Cfg['SEED_ON_DEPLOY']
    $doSeed = (($wasFresh -and ($seedOnDeploy -ne '0')) -or ($seedOnDeploy -eq '1')) `
        -and (Test-Path (Join-Path $paths.PkgDir 'app\db\seed.py'))
    if ($doSeed) {
        W-Step "seed（app.db.seed；首次部署=$wasFresh, SEED_ON_DEPLOY=$seedOnDeploy）"
        if (-not $script:Cfg['SEED_ADMIN_PASSWORD'] -or -not $script:Cfg['SEED_DEMO_PASSWORD']) {
            W-Warn "SEED_ADMIN_PASSWORD / SEED_DEMO_PASSWORD 未在 deploy.env 配置——非 debug 模式 seed 会拒绝默认密码"
        }
        $prevA = $env:SEED_ADMIN_PASSWORD; $prevB = $env:SEED_DEMO_PASSWORD
        $env:SEED_ADMIN_PASSWORD = $script:Cfg['SEED_ADMIN_PASSWORD']
        $env:SEED_DEMO_PASSWORD = $script:Cfg['SEED_DEMO_PASSWORD']
        Push-Location $paths.PkgDir
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        & $venvPython -m app.db.seed 2>&1 | ForEach-Object { Write-Host "    $_" }
        $rc = $LASTEXITCODE
        $ErrorActionPreference = $prev
        Pop-Location
        $env:SEED_ADMIN_PASSWORD = $prevA; $env:SEED_DEMO_PASSWORD = $prevB
        if ($rc -ne 0) {
            W-Warn "seed 失败（exit=$rc）——不阻塞部署（DB schema 已就位，可手工补跑 seed）"
        } else {
            W-OK "seed 完成"
        }
    }

    # ── 9. 服务化 + 重启（service=宝塔 Python 项目服务；user-session=会话进程）──
    if (-not (channel_python_install -Id $Id -PkgDir $paths.PkgDir)) { return $false }
    if (-not (channel_python_restart -Id $Id)) { return $false }

    # ── 10. 健康门（默认 12 次 ×5s + 单次 5s 超时；HEALTH_ATTEMPTS 可按目标机启动耗时覆写；失败自动回滚最近备份（D3））──
    $healthUrl = [string]$comp.healthUrl
    $healthAttempts = if ($script:Cfg['HEALTH_ATTEMPTS']) { [int]$script:Cfg['HEALTH_ATTEMPTS'] } else { 12 }
    if ($NoRestart) {
        W-Warn "-NoRestart：服务未启动，跳过健康门"
    } elseif (-not (Invoke-HealthCheck -HealthUrl $healthUrl -Attempts $healthAttempts -DelaySec 5)) {
        $bakRoot = Join-Path (Join-Path $script:ProjectBase 'backup') $Id
        $hasBak = (Get-ChildItem $bakRoot -Directory -ErrorAction SilentlyContinue | Measure-Object).Count -gt 0
        if ($hasBak) {
            # D3（2026-11-25 评审）：健康门失败自动回滚——此前仅提示不回滚，
            # 夜间/无人值守部署会留下一个不健康的生产实例跑到底。
            W-Warn "健康检查未通过 —— 自动回滚到最近备份（D3）"
            if (Invoke-ComponentRollback -Id $Id -To 'latest') { return $false }
            W-Err "自动回滚失败 —— 请手工处理: .\deploy-win-baota.ps1 $Id -Rollback"
            return $false
        }
        W-Err "健康检查未通过（无可用备份，跳过自动回滚）—— 查看日志排查"
        return $false
    }

    # ── 11. 审计（与 Linux 侧 deploy.log 同格式）──
    $auditDir = Join-Path (Join-Path $script:ProjectBase 'uploads') ''
    if (-not (Test-Path $auditDir)) { New-Item -ItemType Directory -Path $auditDir -Force | Out-Null }
    $auditLine = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | DEPLOY-OK | $Id | $($artifact.Name) | hosting=$($comp.process.hosting) | channel=baota-win"
    [System.IO.File]::AppendAllText((Join-Path $auditDir 'deploy.log'), $auditLine + "`n", $global:PS_UTF8_NO_BOM)
    W-OK "部署完成: $Id"
    return $true
}

# ══════════════════════════════════════════════════════════════════
# 回滚（等价 core/backup-rollback.sh）
# ══════════════════════════════════════════════════════════════════
function Invoke-ComponentRollback {
    param([Parameter(Mandatory)][string]$Id, [string]$To = "")
    $comp = $script:CompMap[$Id]
    if (-not $comp) { W-Err "未知组件: $Id"; return $false }
    $paths = Get-CompPaths $comp
    $bakRoot = Join-Path (Join-Path $script:ProjectBase 'backup') $Id
    $baks = Get-ChildItem $bakRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending
    if (-not $baks -or $baks.Count -eq 0) { W-Err "$Id 无可用备份: $bakRoot"; return $false }

    $chosen = $null
    if ($To -and $To -ne 'latest') {
        $chosen = $baks | Where-Object { $_.Name -eq $To } | Select-Object -First 1
        if (-not $chosen) { W-Err "备份不存在: $To"; return $false }
    } elseif (-not $To -and -not $Yes) {
        W-Info "可用备份（最新在前）:"
        for ($i = 0; $i -lt $baks.Count; $i++) { Write-Host "  [$($i+1)] $($baks[$i].Name)" }
        $sel = Read-Host "选择回滚点 [1-$($baks.Count)]（回车=最新）"
        $n = if ($sel) { [int]$sel } else { 1 }
        $chosen = $baks[$n - 1]
    } else {
        $chosen = $baks[0]
    }
    # ★2026-12-08 防呆：首次部署（PKG_DIR 原本为空/只有机器资产）产生的"空壳备份"
    #   不含 VERSION——回滚到它等于清空代码（2026-12-08 桥部署实测踩坑）。此处阻止。
    $comp2 = $script:CompMap[$Id]
    if ($comp2.kind -eq 'python' -and -not (Test-Path (Join-Path $chosen.FullName 'VERSION'))) {
        W-Err "备份 $($chosen.Name) 是空壳（无 VERSION，首次部署前状态）——回滚将清空代码，已阻止"
        W-Info "如确要回到空状态请手工处理；正常请改用其它备份或直接重新部署"
        return $false
    }
    W-Step "回滚 $Id → $($chosen.Name)"

    # 停服（形态自适应）→ 还原内容（排除 .venv 保留现有环境）→ 重启
    $hosting = if ($comp2.process.hosting) { [string]$comp2.process.hosting } else { 'service' }
    if ($hosting -eq 'user-session') {
        Stop-UserSessionProc -Svc $Id -PkgDir $paths.PkgDir | Out-Null
    } else {
        $svc = Get-PyServiceName -CompId $Id
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { Stop-Service -Name $svc -Force -ErrorAction SilentlyContinue } catch { }
        $ErrorActionPreference = $prev
    }

    # 机器资产保护（D-F2 同口径，2026-11-26 回滚路径补齐——此前仅部署路径有）：
    #   *.bat = schtasks/守护任务动作目标；config\config.ini = 机器调优资产（端口/凭据）
    #   均不随版本回退：清空前 stash，robocopy 排除，还原后恢复现值
    $machineCfg = Join-Path $paths.PkgDir 'config\config.ini'
    $cfgStash = $null
    if (Test-Path $machineCfg) {
        $cfgStash = Join-Path $env:TEMP "deploybaotawin-cfg-rb-$Id.ini"
        Copy-Item $machineCfg $cfgStash -Force
    }
    Get-ChildItem $paths.PkgDir -Force | Where-Object {
        $_.Name -notin @('.env', '.venv', 'logs', 'data') -and $_.Extension -ne '.bat'
    } | ForEach-Object {
        if ($_.PSIsContainer) { Remove-BuildDir $_.FullName } else { Remove-BuildFile $_.FullName }
    }
    robocopy $chosen.FullName $paths.PkgDir '/E' '/XD' (Join-Path $chosen.FullName '.venv') `
        '/XF' 'config.ini' '*.bat' `
        '/NFL' '/NDL' '/NJH' '/NJS' '/NC' '/NS' 2>$null | Out-Null
    if ($LASTEXITCODE -ge 8) { W-Err "回滚复制失败"; return $false }
    if ($cfgStash -and (Test-Path $cfgStash)) {
        New-Item (Split-Path $machineCfg -Parent) -ItemType Directory -Force | Out-Null
        Copy-Item $cfgStash $machineCfg -Force
        Remove-BuildFile $cfgStash
        W-OK "已保留机器资产: config\config.ini（*.bat 未受回滚影响）"
    }

    if (-not $NoRestart) { channel_python_restart -Id $Id | Out-Null }
    $auditDir0 = Join-Path $script:ProjectBase 'uploads'
    if (-not (Test-Path $auditDir0)) { New-Item -ItemType Directory -Path $auditDir0 -Force | Out-Null }
    $auditLine = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | ROLLBACK | $Id | backup=$($chosen.Name) | channel=baota-win"
    [System.IO.File]::AppendAllText((Join-Path $auditDir0 'deploy.log'), $auditLine + "`n", $global:PS_UTF8_NO_BOM)
    W-OK "回滚完成: $Id → $($chosen.Name)"
    return $true
}

# ══════════════════════════════════════════════════════════════════
# 主入口
# ══════════════════════════════════════════════════════════════════

Load-DeployBaotaWinEnv
Load-ManifestBaotaWin
Assert-ChannelVerbs

# ── -List ──
if ($List) {
    W-Banner "可用组件（baota-win 通道可部署 = kind python / frontend）"
    foreach ($p in $script:Manifest.projects) {
        $ok = $p.kind -in @('python', 'frontend')
        $flag = if ($ok) { "✓ $($p.kind)" } else { "× $($p.kind)（baota-win 通道不支持）" }
        $en = if ($p.enabled) { "" } else { " [disabled]" }
        Write-Host ("  {0,-22} {1} {2}" -f $p.id, $flag, $en)
    }
    exit 0
}

# ── -History（等价 deploy.sh --history）──
if ($History) {
    $log = Join-Path (Join-Path $script:ProjectBase 'uploads') 'deploy.log'
    if (Test-Path $log) { Get-Content $log -Tail 50 } else { W-Warn "无部署历史: $log" }
    exit 0
}

# ── -Status ──
if ($Status) { channel_status; exit 0 }

# ── -Logs ──
if ($Logs) {
    $svc = if ($Service) { $Service } elseif ($Components.Count -gt 0) { $Components[0] } else { "" }
    if (-not $svc) { W-Err "-Logs 需要服务名（-Service <name> 或位置参数）"; exit 1 }
    $ok = channel_logs -Svc $svc -Mode $LogMode
    exit $(if ($ok) { 0 } else { 1 })
}

# ── 组件解析（支持组件 id / 逗号串 / all）──
$selected = @()
if ($Components.Count -gt 0) {
    $flat = $Components | ForEach-Object { $_ -split ',' } | Where-Object { $_ }
    foreach ($id in $flat) {
        $id = $id.Trim()
        if ($id -eq 'all') {
            $selected += @($script:Manifest.projects | Where-Object { $_.enabled -and $_.kind -in @('python', 'frontend') })
        } elseif ($script:CompMap.ContainsKey($id)) {
            $selected += $script:CompMap[$id]
        } else {
            W-Err "未知组件: $id（-List 查看；组名未在 baota-win 通道支持，请用组件 id）"
            exit 1
        }
    }
}
$selected = @($selected | Sort-Object id -Unique)
if ($selected.Count -eq 0) { W-Err "未选择任何组件"; exit 1 }

# ── 宝塔前置校验（部署/回滚/仅重启前；-List/-Status/-Logs 不需要）──
if (-not (Assert-BtPreflight -CompIds $selected.Id)) { exit 1 }

# ── 部署 / 回滚 / 仅重启 分发 ──
$succeeded = @(); $failed = @()
if ($RestartOnly) {
    foreach ($c in $selected) {
        if ($c.kind -eq 'frontend') { W-Warn "$c.id 是 frontend，无服务可重启，跳过"; continue }
        if (channel_python_restart -Id $c.id) { $succeeded += $c.id } else { $failed += $c.id }
        $hurl = [string]$c.healthUrl
        if ($succeeded -contains $c.id -and $hurl) {
            $healthAttempts = if ($script:Cfg['HEALTH_ATTEMPTS']) { [int]$script:Cfg['HEALTH_ATTEMPTS'] } else { 12 }
            if (-not (Invoke-HealthCheck -HealthUrl $hurl -Attempts $healthAttempts -DelaySec 5)) {
                $succeeded = @($succeeded | Where-Object { $_ -ne $c.id })
                $failed += $c.id
            }
        }
    }
    W-Banner "重启结果"
    if ($succeeded.Count -gt 0) { W-OK "成功: $($succeeded -join ', ')" }
    if ($failed.Count -gt 0) { W-Err "失败: $($failed -join ', ')"; exit 1 }
    exit 0
}
if ($Rollback -or $RollbackTo) {
    foreach ($c in $selected) {
        if (Invoke-ComponentRollback -Id $c.id -To $RollbackTo) { $succeeded += $c.id } else { $failed += $c.id }
    }
} else {
    # 部署顺序：按 id 稳定序（frontend 先于 python 无依赖关系，幂等）
    if (-not (Enter-DeployLock)) { exit 1 }
    try {
        foreach ($c in $selected) {
            if (Invoke-ComponentDeploy -Id $c.id) { $succeeded += $c.id } else { $failed += $c.id }
        }
    } finally {
        Exit-DeployLock
    }
}

W-Banner "执行结果"
if ($succeeded.Count -gt 0) { W-OK "成功: $($succeeded -join ', ')" }
if ($failed.Count -gt 0) {
    W-Err "失败: $($failed -join ', ')"
    W-Warn "失败组件已保留备份，可回滚: .\deploy-win-baota.ps1 <id> -Rollback"
    exit 1
}
