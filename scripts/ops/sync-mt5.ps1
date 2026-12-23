# ══════════════════════════════════════════════════════════════════
# sync-mt5.ps1 — Windows Server 版 MT5 五表从 B 增量同步（与 ops/sync-mt5.sh 同逻辑）
#
# 适用：A 机（Windows Server + 本机 PostgreSQL）需要以 B 为数据源同步
# fin_mt5_* 五表时。当前 A 机使用本机 PG/Redis、未连 WG，故默认仅做参数
# 校验与本机连通性检查；接入 B 库后按 crontab/计划任务每 10 分钟调用即可。
#
# 凭据：来自 EnvFile（默认 C:\deploy\configs\sync-mt5.env，ACL 限管理员）
#       或环境变量 B_PGPASSWORD / L_PGPASSWORD / B_HOST，严禁写入本脚本或入库。
# 注意：禁止 TRUNCATE fin_mt5_accounts CASCADE —— 外键会级联清空其余四表。
# ══════════════════════════════════════════════════════════════════
param(
    [string]$EnvFile = 'C:\deploy\configs\sync-mt5.env',
    [string]$PsqlPath = 'D:\Program Files\PostgreSQL\19\bin\psql.exe',
    [string]$BHost = '10.10.0.2',
    [string]$LocalDb = 'quant_zc',
    [string]$RemoteDb = 'quant_zc',
    [string]$LockFile = 'C:\deploy\configs\sync-mt5.lock',
    [switch]$CheckOnly
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

function Read-KeyValueFile([string]$Path) {
    $map = @{}
    if (-not (Test-Path $Path)) { return $map }
    foreach ($line in [IO.File]::ReadAllLines($Path)) {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith('#') -or -not $t.Contains('=')) { continue }
        $k, $v = $t.Split('=', 2)
        $map[$k.Trim()] = $v.Trim().Trim('"').Trim("'")
    }
    return $map
}

$cfg = Read-KeyValueFile $EnvFile
$B_PGPASSWORD = if ($env:B_PGPASSWORD) { $env:B_PGPASSWORD } else { $cfg['B_PGPASSWORD'] }
$L_PGPASSWORD = if ($env:L_PGPASSWORD) { $env:L_PGPASSWORD } else { $cfg['L_PGPASSWORD'] }
$BHost        = if ($env:B_HOST)       { $env:B_HOST }       else { if ($cfg['B_HOST']) { $cfg['B_HOST'] } else { $BHost } }
if ($cfg['PsqlPath']) { $PsqlPath = $cfg['PsqlPath'] }

if (-not (Test-Path $PsqlPath)) { throw "psql.exe 不存在: $PsqlPath" }
if (-not $L_PGPASSWORD) { throw "L_PGPASSWORD 未配置（检查 $EnvFile 或环境变量）" }
if (-not $CheckOnly -and -not $B_PGPASSWORD) { throw "B_PGPASSWORD 未配置（检查 $EnvFile 或环境变量）" }
function Invoke-Psql([string]$Password, [string]$HostName, [string]$Db, [string[]]$PsqlArgs) {
    $old = $env:PGPASSWORD
    try {
        $env:PGPASSWORD = $Password
        $out = & $PsqlPath -U root -h $HostName -d $Db -v ON_ERROR_STOP=1 @PsqlArgs 2>$null
        if ($LASTEXITCODE -ne 0) { throw "psql 失败 ($HostName/$Db)，退出码 $LASTEXITCODE" }
        return ((($out | Out-String).Trim() -split "`r?`n")[0])
    } finally {
        $env:PGPASSWORD = $old
    }
}

# 单实例互斥（Windows 计划任务并发保护）
$lockStream = $null
try {
    $lockDir = Split-Path $LockFile -Parent
    if (-not (Test-Path $lockDir)) { New-Item -ItemType Directory -Path $lockDir -Force | Out-Null }
    $lockStream = [IO.File]::Open($LockFile, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
} catch [IO.IOException] {
    Write-Host "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') another sync-mt5 running, skip"
    exit 0
}
try {
    $localHealth = Invoke-Psql $L_PGPASSWORD 'localhost' $LocalDb @('-Atc', 'SELECT 1')
    if ($localHealth -ne '1') { throw "本机库连通性检查失败: $LocalDb" }
    if ($CheckOnly) { Write-Host "[OK] 本机 psql/库可用；未连接 B。接入 WG 后去掉 -CheckOnly 即可增量同步"; exit 0 }

    $remoteHealth = Invoke-Psql $B_PGPASSWORD $BHost $RemoteDb @('-Atc', 'SELECT 1')
    if ($remoteHealth -ne '1') { throw "B 库连通性检查失败: $BHost/$RemoteDb（检查 WireGuard）" }

    function Expand-GzipBytes([byte[]]$Bytes, [string]$OutPath) {
        $ms = New-Object IO.MemoryStream(, $Bytes)
        $gz = New-Object IO.Compression.GZipStream($ms, [IO.Compression.CompressionMode]::Decompress)
        $fs = [IO.File]::Create($OutPath)
        try { $gz.CopyTo($fs) } finally { $fs.Dispose(); $gz.Dispose(); $ms.Dispose() }
    }

    function Get-RemoteTableCsv([string]$Table, [string]$Where) {
        $gz = "/tmp/sync_${Table}.csv.gz"
        $csv = Join-Path $env:TEMP "sync_${Table}.csv"
        # B 端服务端 COPY TO PROGRAM 压缩；单条 psql base64 取回，避免明文 CSV 跨低带宽隧道
        [void](Invoke-Psql $B_PGPASSWORD $BHost $RemoteDb @('-c', "COPY (SELECT * FROM $Table $Where) TO PROGRAM 'gzip -1 -c > $gz'"))
        $b64 = Invoke-Psql $B_PGPASSWORD $BHost $RemoteDb @('-Atc', "SELECT encode(pg_read_binary_file('$gz'), 'base64')")
        Expand-GzipBytes ([Convert]::FromBase64String($b64)) $csv
        return $csv
    }

    # 1) 账户表仅 2 行且含可变配置：临时表 + UPSERT，不 TRUNCATE
    $accountsCsv = Get-RemoteTableCsv 'fin_mt5_accounts' ''
    $unixCsv = ($accountsCsv -replace '\\', '/')
    $sqlFile = Join-Path $env:TEMP 'sync_mt5_accounts.sql'
    @"
CREATE TEMP TABLE _sync_mt5_accounts (LIKE fin_mt5_accounts);
\copy _sync_mt5_accounts FROM '$unixCsv'
INSERT INTO fin_mt5_accounts
SELECT * FROM _sync_mt5_accounts
ON CONFLICT (id) DO UPDATE SET
  login=EXCLUDED.login, server=EXCLUDED.server, password=EXCLUDED.password,
  strategy=EXCLUDED.strategy, status=EXCLUDED.status, sort_order=EXCLUDED.sort_order,
  created_at=EXCLUDED.created_at, updated_at=EXCLUDED.updated_at,
  dashboard_visible=EXCLUDED.dashboard_visible;
"@ | Set-Content -Path $sqlFile -Encoding UTF8
    [void](Invoke-Psql $L_PGPASSWORD 'localhost' $LocalDb @('-f', $sqlFile))
    Remove-Item -Force $accountsCsv, $sqlFile -ErrorAction SilentlyContinue

    # 2) 追加型表按 id 增量，绝不 TRUNCATE 大表
    foreach ($t in @('fin_mt5_snapshots', 'fin_mt5_deals', 'fin_mt5_quotes', 'fin_mt5_equity_samples')) {
        $maxId = Invoke-Psql $L_PGPASSWORD 'localhost' $LocalDb @('-Atc', "SELECT COALESCE(max(id),0) FROM $t")
        $cnt = [int](Invoke-Psql $B_PGPASSWORD $BHost $RemoteDb @('-Atc', "SELECT count(*) FROM $t WHERE id > $maxId"))
        if ($cnt -eq 0) {
            Write-Host "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $t up to date (max_id=$maxId)"
            continue
        }
        $csv = Get-RemoteTableCsv $t "WHERE id > $maxId ORDER BY id"
        $unixPath = ($csv -replace '\\', '/')
        [void](Invoke-Psql $L_PGPASSWORD 'localhost' $LocalDb @('-c', "\copy $t FROM '$unixPath'"))
        Remove-Item -Force $csv -ErrorAction SilentlyContinue
        $newMax = Invoke-Psql $L_PGPASSWORD 'localhost' $LocalDb @('-Atc', "SELECT max(id) FROM $t")
        Write-Host "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $t +$cnt rows (max_id=$maxId -> $newMax)"
    }
} finally {
    $lockStream.Dispose()
    Remove-Item -Force $LockFile -ErrorAction SilentlyContinue
}
