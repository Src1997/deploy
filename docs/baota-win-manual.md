# winvm 宝塔化部署 · 人工使用文档

> 给人类运维的日常操作手册。技术细节与 AI 协作流程见
> [baota-win-ai-guide.md](baota-win-ai-guide.md) 与 [baota-win-implementation-2026-11-25.md](baota-win-implementation-2026-11-25.md)。
>
> ★ 2026-12-08 三装机定版：目标系统 **Windows Server 2019**（NAT 模式，
> 宿主经 `127.0.0.1:2224 → guest 22` SSH）。PG = **宝塔面板原生安装 15.1**
> （2019 白名单放行；2022/2025 白名单只有 11 → 版本硬门槛拒绝部署，
> 无绕行方案）。新机装机用 `scripts\ops\bootstrap-winvm.ps1`（见 §10）。

## 1. 这台机器是什么

winvm 是金融项目的 Windows 全栈部署机：宝塔面板统一管理网站/nginx/Redis/
Python 项目/PostgreSQL（全部走宝塔，2026-12-08 拍板），MT5 行情桥跑在管理员
桌面会话。**没有 NSSM**，一切"后台服务"不是宝塔项目就是原生服务。

## 2. 常用入口

| 什么 | 在哪 |
|---|---|
| 宝塔面板 | VM 上 http://127.0.0.1:8888/<admin_path>（admin_path 与账号见面板；NAT 未转发 8888 时宿主先开 SSH 隧道 `ssh -N -L 8888:127.0.0.1:8888 winvm`） |
| C 端（前端静态） | 面板 → 网站 → HTML项目 → fin.local（`project_type=html`；root = C:\wwwroot\project\financial\financial-web\dist） |
| Admin（前端静态） | 面板 → 网站 → HTML项目 → financial-admin.local（同为 HTML 前端；正式入口 `/admin/`，root = C:\wwwroot\project\financial\financial-admin\dist） |
| Python 项目 | 面板 → 网站 → Python项目 → financial-api（对应 Windows 服务 `python_site_financial-api`） |
| MT5 桥守护 | 面板 → 计划任务 → 「MT5桥守护」（每 5 分钟） |
| Redis | 面板 → 软件商店 → Redis（仅本机监听，需要密码；见受控 env `REDIS_PASSWORD`） |
| PostgreSQL | 服务 `postgresql-x64-16`（EDB 16.9 装在 C:\BtSoft\pgsql\16，**面板 PG 管理器托管**，version.pl 接管）。⚠️ 面板原生装不了 PG16，根因见 §10.1.1 |
| 部署脚本 | 目标机 C:\deploy\scripts\deploy-win-baota.ps1；仓库 D:\Workspace\deploy |

## 3. 发一次版（标准流程）

在**开发机** D:\Workspace\deploy 执行：

```powershell
# ① 打包要发的组件
powershell -File scripts\pack.ps1 financial-api
#   前端: financial-web / financial-admin；桥: mt5-bridge

# ② 把包和脚本同步到目标机
scp dist\packages\<新包> winvm:C:/deploy/dist/packages/
scp scripts\deploy-win-baota.ps1 winvm:C:/deploy/scripts/

# ③ 到目标机部署
ssh winvm "powershell -ExecutionPolicy Bypass -File C:/deploy/scripts/deploy-win-baota.ps1 financial-api -Target server-baota-win -Yes"
```

脚本会自动做：宝塔前置校验 → 备份 → 解压新代码 → 装依赖 → 数据迁移 → 重启服务 → 健康检查。
失败会保留备份并提示回滚命令。

多组件也可一条命令完成“同步工具箱 → 打包 → 传包 → 部署”。A 机示例：

```powershell
pwsh -File scripts/deploy-to-winvm.ps1 financial-api,financial-web `
  -SshHost serverA-win -EnvFile C:/deploy/deploy.env.serverA-win -Yes
# 已有包时加 -SkipPack；组件既可用逗号分隔，也可用 PowerShell 数组。
```

`-EnvFile` 会传到远端部署器，避免误用默认 `deploy.env.server-baota-win`。
远端解包/删除使用 Windows cmd 兼容路径，组件参数统一规范化后再查找最新包。

## 4. 日常操作速查

```powershell
# 看全部服务状态
ssh winvm "powershell -ExecutionPolicy Bypass -File C:/deploy/scripts/deploy-win-baota.ps1 -Target server-baota-win -Status"

# 看后端日志（最近 50 行；follow=实时，error=只看错误）
ssh winvm "powershell -ExecutionPolicy Bypass -File C:/deploy/scripts/deploy-win-baota.ps1 -Target server-baota-win -Logs financial-api -Mode 50"

# 只重启后端（改完配置后用）
ssh winvm "powershell -ExecutionPolicy Bypass -File C:/deploy/scripts/deploy-win-baota.ps1 financial-api -Target server-baota-win -RestartOnly -Yes"

# 回滚到上一版（交互选备份点）
ssh winvm "powershell -ExecutionPolicy Bypass -File C:/deploy/scripts/deploy-win-baota.ps1 financial-api -Target server-baota-win -Rollback"
```

浏览器验证：打开 http://192.168.31.200/ （行情页）、http://192.168.31.200/admin/ （管理后台）、
http://192.168.31.200/api/health （应返回含 `"status":"ok"`）。

## 5. 出问题怎么办

| 现象 | 人工处理 |
|---|---|
| 网站打不开 | 远程桌面登录 winvm → 宝塔面板 → 网站，看 nginx 是否运行、站点是否停止 |
| /api/health 报错 | 面板 → Python项目 → financial-api → 日志，或直接重启项目；服务名 `python_site_financial-api` 也可在 services.msc 重启 |
| 数据库错误 | services.msc → `postgresql-x64-16` 是否运行（PG16 不归宝塔管；启动失败看 `C:\BtSoft\pgsql\16\data\pg.log`） |
| 行情不动（MT5 桥） | ① 等 5 分钟（守护任务会自动拉起）② 不行就远程桌面确认 **Administrator 已登录桌面**（桥跑在桌面会话里，注销会挂）③ 手动跑任务计划程序里的 `mt5-bridge` 任务 |
| 部署失败 | 输出里有备份路径；用 `-Rollback` 回滚后排查，别硬再发 |
| 忘记面板密码 | winvm 上管理员 PowerShell 执行 `cd C:\BtSoft\panel && python tools.py panel` 重置 |

### 5.1 VM 重启/断电恢复后必查（2026-11-26 实证）

| 检查项 | 现象与处置 |
|---|---|
| 宝塔面板服务 | btPanel/btTask/BTAGService 可能 Stopped（8888 不通、deploy preflight 失败"无法连接远程服务器"）→ 管理员 PowerShell：`Start-Service btPanel,btTask,BTAGService`；**建议核查其自启配置** |
| api 服务 | `python_site_financial-api` 可能 Stopped → services.msc 或面板启动 |
| MT5 桥 | 计划任务 `mt5-bridge` **每 5 分钟**、仅交互式（`/it`）——必须 **Administrator 已登录桌面**；任务执行 `package\run_bridge_task.bat`，检测 9199 未监听才拉起，进程在 Session 1。再看 `/health`（`mt5Initialized`）：若为 false，通常是 **MT5 终端未启动/未登录**——桥每 10s 探测 `terminal64.exe`，登录后自动 initialize（2026-12-08 实测） |
| RCC 配置 | 若发现 api→桥 401/地址缺失，查 `fin_data_source_configs` 的 `ea.api_base_url` / `ea.api_token`（2026-11-26 曾发现丢失并补插；token 与桥 config.ini `[server] api_token` 同值） |
| 前端验证 | 浏览器访问 `http://192.168.31.200/`（注意：**127.0.0.1 Host 会落 nginx 默认 server**，非 D-F1 复发） |

> 另：pack.ps1 依赖 config_loader.py（scripts/core/），脚本有更新时同步 `scripts\` 与 `project-configs\` 到目标机，勿只传 deploy-win-baota.ps1。

## 6. 每次宝塔升级后必查

1. 网站 fin.local 正常：首页/后台/api 三件套 200，且**首页页面标题是「深量科技」**
   （宝塔建站/重装站点时会往站点根写默认欢迎页，只看 200 看不出来）。
2. 计划任务「MT5桥守护」的安全选项仍是：**登录用户 + 最高权限 + 不勾"不管用户是否登录"**。
   （升级可能重置此选项 → MT5 桥会挂）
3. Administrator 保持登录状态（桥依赖桌面会话；重启后需登录一次）。
4. `deploy-win-baota.ps1 -Status` 两个核心服务 RUNNING。

> 若首页变成 "Welcome to nginx!"：重发一次前端即可恢复 ——
> `deploy-win-baota.ps1 financial-web -Target server-baota-win -Yes`

## 7. 备份与回滚

- 每次部署自动备份到 `C:\wwwroot\project\backup\<组件id>\<时间戳>\`，默认留 5 份。
- `.env`、`.venv`、`logs`、`data` 不在备份/清空范围（部署永不动它们）。
- 数据库备份：宝塔面板 → 数据库 → 定期备份（如未配置建议开启）。

## 8. Worker 守护任务（financial-workers-guard，2026-11-27）

schtasks `\financial-workers-guard` 每 5 分钟跑 `C:\deploy\scripts\win-worker-guard.ps1`：

- **arq worker**：进程存活检查，缺失即按需拉起（VM 重启后不再手工补）；
- **streaming worker**：按 package `.env` 的 `APP_ROLE` / `CRAWLER_ENABLED` 决定启停
  （api 形态按设计不运行，health 里显示 disabled 不算 degraded）；
- **部署窗口豁免**：90s 内有包文件写入（`.venv`/`logs`/`*.pyc` 除外）→ 本轮跳过，
  避免落在部署中间对半写包拉起 worker；部署收尾触发的守护经
  `C:\deploy\scripts\worker-guard.nowait` 标记豁免该检查（守护消费后即删）。

**运维三条铁律**：

1. **手工恢复 worker 一律走 `schtasks /run /tn financial-workers-guard`**——
   ssh 会话里直接跑守护/拉起的进程是 ssh 子进程，**ssh 断开即死**（实测两次踩坑）。
2. **venv 双进程是正常结构**：`.venv\Scripts\python.exe`（启动器）+ 系统
   `Python312\python.exe`（真实子进程，占端口的通常是他）——不要按
   ExecutablePath 杀"非 venv 路径"进程（2026-11-27 误杀教训）。
3. 排查顺序：`Get-CimInstance Win32_Process -Filter "Name='python.exe'"`
   看命令行 → `logs\arq-worker.err.log` → `/api/health/detailed` 的 arq 字段。

## 9. 已知探针陷阱

- winvm 上 `Invoke-WebRequest http://127.0.0.1/` 落 **nginx 默认 server**（返回 640
  字节默认页，不是站点）——web 验证必须用 `http://192.168.31.200/` 或
  `Host: fin.local`（D-F1 口径，2026-11-27 再次踩到）。

## 9.1 MT5 部署形态：服务器 DB 与客户本地 HTTP 严格分开

| 形态 | 适用 | 桥配置 | 账号来源 | 数据去向 |
|---|---|---|---|---|
| `server-db`（纯 Win 服务器） | MT5 终端与 API/PG 同机，A 机即用此模式 | `accounts_from_db=true`、`persist_to_db=true`、`uploader.enabled=false`、`preflight.check_cloud=false`、`reuse_session=false` | `fin_mt5_accounts`，密码为 Fernet 密文 | 桥直接写 `fin_mt5_snapshots/deals/positions` 等表；Redis 发布仍受 admin `mt5.feed_enabled` 控制 |
| `local-http`（客户本地采集器） | 客户电脑运行 MT5，不在服务器上 | `accounts_from_db=false`、`persist_to_db=false`、`uploader.enabled=true` | 本机 `config/accounts.json` | 通过 `/api/mt5-collector/ingest` 与 per-user 上报 Key 写远端 API |

服务器 DB 模式的密钥必须满足：

- API `.env` 的 `EA_MT5_PASSWORD_FERNET_KEY` 与受控 `deploy.env` 完全一致；桥 runner 从后者注入 `MT5_BRIDGE_FERNET_KEY`。
- 首次由部署器生成并回填；已有密文后**禁止轮换**，否则历史密码无法解密。
- `PG_PASSWORD` 由 runner 注入 `MT5_BRIDGE_DB_PASSWORD`，不要写进 `config.ini`。

首次把已有 `accounts.json` 导入服务器库（只执行一次；导入后将源文件移出桥配置）：

```powershell
$env:MT5_BRIDGE_FERNET_KEY = '<从受控 env 读取，勿写入命令行历史/文档>'
C:\wwwroot\project\mt5-bridge\package\.venv\Scripts\python.exe `
  C:\wwwroot\project\mt5-bridge\package\scripts\migrate_password_encrypt.py `
  --host 127.0.0.1 --port 5432 --user root --database quant_zc `
  --accounts-json C:\path\to\accounts.json `
  --owner-user-id seed_admin --from-channel local_agent --to-channel remote_bridge `
  --dry-run
# dry-run 成功后去掉 --dry-run；PG 密码用 PGPASSWORD 或受控环境注入。
```

日常收敛与任务注册：

```powershell
powershell -File C:\deploy\scripts\ops\configure-mt5-server-db.ps1 `
  -EnvFile C:\deploy\deploy.env.serverA-win `
  -PackageDir C:\wwwroot\project\mt5-bridge\package
powershell -File C:\deploy\scripts\ops\register-mt5-task.ps1 `
  -TaskName MT5BridgeA -RunnerPath C:\deploy\scripts\win-mt5-bridge-runner.ps1 `
  -EnvFile C:\deploy\deploy.env.serverA-win `
  -PackageDir C:\wwwroot\project\mt5-bridge\package
```

`/health` 必须看到 `accountsFromDb=true`、`dbPersistEnabled=true`、`uploaderEnabled=false`。
MT5 桥必须与已登录桌面用户同会话；可断开 RDP，但不能注销 Windows。

## 9.2 客户本机采集器（local-http）自启与守护（2026-12-24）

`D:\mt5-local-collector`（9099/health → HTTP push 到 financial-api `/api/mt5-collector/ingest`）
与服务器 DB 模式共用 MT5 IPC 约束：必须在**已登录桌面用户会话**运行，不能做成
LocalSystem/Session 0 服务（`MT5BridgeService` 已弃用、保持 Disabled）。

工具箱落位（随 `deploy` 仓库分发；**部署机 ≠ 目标机**，这两个脚本必须与安装包一起下发到目标机，安装器会把守护脚本落到目标机本地目录）：

| 文件（工具箱源） | 作用 |
|---|---|
| `scripts/ops/mt5-local-collector-guard.py` | 守护脚本源：单实例互斥锁 + 每 60s 巡检 `/health`，异常退出自动拉起；token 从 `<root>\start_collector.bat` 运行时读取（不落 Git），保留 `NO_PROXY` 直连 WireGuard 内网；进程判活用 Toolhelp32 API（不用 `tasklist`/`sc.exe`，避免中文 Windows GBK 解码异常与安全策略拦截） |
| `scripts/ops/install-mt5-local-collector.ps1` | 安装器：先把 guard 复制到目标机本地 `<InstallDir>`（默认 `<CollectorRoot>`，文件名 `mt5-local-collector-guard.py`），再注册交互计划任务或 Startup 兜底、立即拉起并等待 `/health`、支持卸载 |

★**自包含红线**：任务/启动项只指向目标机本地副本 `<InstallDir>\mt5-local-collector-guard.py`，
**绝不引用工具箱/构建机路径**（如 `D:\Workspace\deploy`）；下发后即使移走工具箱也不影响运行
（对应 `AGENTS.md` #3 dist 自包含）。

**安装（推荐，目标机管理员 PowerShell；任务与 `register-mt5-task.ps1` 同为 `/it` 交互令牌，不会落 Session 0）：**

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File C:\deploy\scripts\ops\install-mt5-local-collector.ps1
# 非默认采集器目录追加 -CollectorRoot D:\mt5-local-collector；自定义守护脚本落位追加 -InstallDir <dir>
```

注册任务 `MT5LocalCollectorGuard`：AtLogOn 延迟 1 分钟 + 每 5 分钟重复、
`Interactive` / `Highest`、有界失败重启；执行 `<root>\.venv\Scripts\pythonw.exe "<InstallDir>\mt5-local-collector-guard.py" --root <root> --loop`。
成功后等待 `http://127.0.0.1:9099/health`（最多 60s），日志在 `<root>\logs\guard.log`。

**无管理员权限时的兜底**（标准用户令牌无法注册计划任务）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File C:\deploy\scripts\ops\install-mt5-local-collector.ps1 -UseStartupFallback
```

写入启动目录 `mt5-collector-autostart.bat`，登录后无窗口启动目标机本地的同一守护循环。
★不要改回裸 `call start_collector.bat`：开机时终端未就绪或初始化失败会落到 `pause` 挂死，且无自愈。

**卸载**：追加 `-Uninstall`（Startup 兜底需再加 `-UseStartupFallback`；加 `-RemoveDeployedScript` 一并删除本地守护副本）。

**换机器复现顺序**：把 `install-mt5-local-collector.ps1` 与 `mt5-local-collector-guard.py` 一起下发到目标机 `C:\deploy\scripts\ops\` → 部署采集器本体到 `<root>`（含 `.venv`、
`config/accounts.json`、含上报 token 的 `start_collector.bat`，均不入 Git）→ 登录 MT5 终端 →
跑上面的安装命令 → 验证 `/health` 的 `mt5Initialized=true` 与 `logs\mt5_bridge.log` 中
`push 上报成功`。

**排障口径**：

- `/health` 为 `mt5Initialized=false`：多为终端未启动/未登录，登录终端后守护会在下一轮自愈；
  不要用强杀采集器的方式重启，会连带清掉终端登录态。必要时用 `accounts.json` 首账号执行
  `mt5.initialize(path, login/server/password)` 重建会话再拉起采集器。
- 日志 `(-6, 'Terminal: Authorization failed')` 对应账号凭据/授权失效，采集器会隔离该账号；
  `_kill_stale_terminals` 会清理残留终端释放 MCP 端口 22346，属既有策略。
- 上报令牌唯一真源是 `start_collector.bat`，轮换在管理后台重置后同步该文件即可，
  无需改守护脚本或任务。

## 10. 新机初始化（2026-12-08 固化）

新装 WinServer + 宝塔的机器，装机顺序：

1. **面板 UI 手动**：装宝塔 → 软件商店装 nginx / Redis / PostgreSQL管理器 / Python管理器 →
   面板设置开启 API 接口 → 装**系统级 CPython 3.11+**（tomllib 必需）
2. **同步工具箱**：`C:\deploy\` 下放 scripts\ + project-configs\ + configs\（= 仓库
   assets\ 的 env 模板）+ deploy.env.server-baota-win
3. **跑 bootstrap**（目标机）：`powershell -ExecutionPolicy Bypass -File
   C:\deploy\scripts\ops\bootstrap-winvm.ps1` —— 自动完成：API 密钥读取回填 env、
   C 端 `fin.local` 与 admin 独立静态条目、nginx `/api/` 反代 + `/admin/` alias +
   C 端 history SPA 回退、Python 项目承载壳注册、**PG 安装/接管**（按 OS 自动选路，见下）、
   root/quant_zc 初始化、自检汇总。已有受支持 PG（含 Server 2022 上的 EDB PG19）时加 `-SkipPG`。
4. **正常部署**：pack → scp → deploy-win-baota.ps1（api 首次部署后 set_python_site
   换真实 uvicorn 命令 → -RestartOnly）

### 10.0 PG 单一路径与版本硬门槛（2026-12-08 拍板）

**PG 一律面板原生安装，工具箱只有这一条路，无绕行方案**（交付包/EDB 安装器路径已删除）。

| OS | 面板白名单 | 结果 |
|---|---|---|
| **2019**（唯一在证版本） | 11~15（bt.cn 有 postgresql-15.1 包，314MB 实证 200） | 面板 UI 装 PG15.1 → bootstrap 接管/对齐密码/建库 |
| **2016** | 11~15 | 理论可行，未验证 |
| **2022 / 2025** | 只有 11 | 面板自动安装路径不满足应用 PG15+ 要求；若机器已有受支持的 PG15+（A 机为 EDB PG19），用 `-SkipPG` 跳过面板安装并显式提供 `PG_ROOT/PG_SERVICE_NAME/PG_USER/PG_PASSWORD`，仍执行版本与连接校验 |

流程：bootstrap -Plan 检出 OS/白名单 → 面板 UI 装 PG15.1 → bootstrap -Apply 自动完成
服务拉起、postgres 密码对齐（面板随机密码 → pg_hba 临时 trust → ALTER USER → 还原，
还原后面板默认即 scram）、root/quant_zc 建、version.pl + 管理器 config.json 接管。

### 10.1 版本陷阱清单（2026-12-08 实证）

| 陷阱 | 处置 |
|---|---|
| 面板「Python环境管理」30 个版本**全是 PyPy** | 只当承载壳展示用；venv 基座固定系统 CPython（WIN_PYTHON），部署器建 venv |
| 面板 PG 白名单按 OS：2019/2016→11~15，2022/2025→只有 11；应用 schema 要 PG15+ | 2019/2016 可走面板 PG15 + bootstrap 接管；2022/2025 不强行用 PG11，已有 PG15+ 时走 `-SkipPG` 接管现有实例 |
| ★**面板 PG 管理器在 WS2022/WS2025 上根本装不了**（2026-12-08 读插件源码实证） | 见下方 §10.1.1 根因拆解；结论：WS2025 只能装 PG11、WS2022 也只能装 PG11，应用要 PG15+ 就必须走 binaries zip 绕过 |
| PS5.1 默认按 **GBK 读 env 文件**（无 BOM UTF-8 的中文注释尾字节会吞 CRLF）→ 注释与下一行合并、紧随的键丢失 | bootstrap 已固定 `-Encoding UTF8` 读 env；env 回填一律 UTF-8 写（ASCII 写毁中文） |
| PS5.1 `-File` 下**未知命名参数不报错**，静默落进 $args（实证：`-Apply` 假跑成默认 Plan 且 exit 0） | bootstrap 同时接受 `-Mode Apply` 与 `-Apply/-Plan` 开关；$args 非空即 fail loud |
| 新面板 API 响应是 **UTF-8**（旧 8.5.2 是 GBK）；固定 GBK 解码会把中文读成乱码、中文匹配全失效 | bootstrap Invoke-Bt 已改"严格 UTF-8 优先、非法字节回落 GBK"双解码 |
| PS5.1 原生参数**剥离内嵌双引号**（`python -c 'print("ok")'` → NameError） | -c 探测一律用无引号表达式（如 `import tomllib` 靠退出码） |
| 新面板建站 `site/add_site` **带 version='00' 会 500"不支持的PHP版本"但记录其实已建** | 建站不带 version 参数；响应"域名已存在"= 之前半成功，直接接管 |
| 新面板无可用站点列表路由（get_site_list 等 404） | 按 get_site_info(siteid) 逐个扫 1..60 按名解析 id（bootstrap Resolve-SiteId） |
| EDB 安装器在 **SSH stdin 管道会话**必挂；官方 binaries 直接在 VM 跑 `initdb` 也必挂（`0xC0000135`，WS2025 实证） | ★2026-12-08 拍板：**放弃一切 PG 绕行**。OS 版本硬门槛——2019 面板原生装 15.1；2022/2025 直接拒绝并提示重装（绕行脚本 prepare-pg16-data.ps1/install-pg.ps1 已删除） |
| 面板 API 密钥重装即变 | bootstrap 自动读 config/api.json 回填 env；旧密钥 500 INTERNAL_ERROR |
| 新面板路由/参数变化 | 路径式 `module/action` 仍通；旧 `site/AddSite` webname 契约已弃（legacy-go 适配器保留给旧面板） |
| 面板 Python 项目创建时会**实际执行启动命令**验证 | 项目目录须先有 `.venv\Scripts\python.exe`（bootstrap 先建裸 venv）；注册用占位命令，部署后 set_python_site 换真实命令 |
| ~~★遗留未解（2026-12-08）：initdb 真模式 `0xC0000135`~~ **已用版本门槛闭环** | 静态依赖全齐、UCRT/VC++ 重装无效、PATH/CD/提权均无效 → **结论：WS2025 环境问题，不修**。工具箱改为 OS 版本硬门槛（2019 才放行），绕行脚本已删除 |
| 新面板 `site/add_site` 在站点记录已落盘后仍可能返回 500「不支持的 PHP 版本: 」 | bootstrap 已改：API 响应失败时回查 `get_site_info`，能解析到站点即视为成功并回填 `BT_SITE_ID`（2026-12-08 修复） |
| PS5.1 `Set-Content -Encoding UTF8` 写 JSON 带 BOM → 宝塔 wrapper 解析卡死、服务 `net start` 报 2186「服务没有响应控制功能」 | 改 `service.json` 的 shell 必须用 `[IO.File]::WriteAllText($p,$json,(New-Object Text.UTF8Encoding $false))` 写无 BOM；随后经 schtasks 提权启动（2026-12-08 实证） |
| ~~api 迁移依赖 `fin_mt5_*` 五表（桥带外建表，不走 alembic）~~ **2026-12-08 已改所有权** | 建表 owner 改为 alembic（真源 `financial-api/app/db/mt5_ddl.py`）：`b8c9d0e1f2a5` 链上首个触碰表族的迁移先幂等建表再加列，`b5c6d7e8f9a0` 补建+校验。新库直接 `alembic upgrade head` 即可，bootstrap 不再手工应用 init_tables.sql，也无需先部署桥 |
| WSL 已弃用 | L1 回归用 Git Bash：`PYTHON=/d/.../python.exe bash tests/run-all.sh`（套件调 python3，须 PYTHON 覆盖） |
| 面板/站点/PG 装到 D 盘等非系统盘 | `BT_SOFT_ROOT` 可显式覆盖；留空时按 `btPanel` 服务路径、`config.json setup_path`、nginx conf 和固定磁盘自动解析。`PROJECT_BASE`、`PACKAGES_DIR`、`PG_ROOT` 同样按目标机填写，禁止默认假设 C 盘 |
| 全新机器缺 `C:\deploy\configs` | `deploy-to-winvm.ps1` 会先创建远端目录再上传 `assets/`；首次 API 部署若缺 `financial-api.env.example`，会在 pip 前 fail-loud，不再等 alembic 报 `POSTGRES_PASSWORD missing` |
| 面板 Python 项目停在占位 `sleep(3600)` | 部署器在重启 service 组件前把 TOML 的 `cmd_win` 写入 `service.json`（无 BOM UTF-8）并校正 `DIR`，随后用有界 `sc stop/start` 与健康门验证 |
| 健康检查/服务停止无限等待、部署锁不释放 | 健康检查使用有界 HttpWebRequest（默认 12 次×5s）；服务停止最多等 10s；锁等待最多 20 分钟，新鲜锁不会被强删 |
| MT5 桥 numpy C 扩展 DLL 初始化失败 | CPython 3.13.11 + `numpy 2.5.5` 在 Server 2022 实测失败；`numpy==2.2.6` + MT5 5.0.6090 导入正常，版本已固定在桥 requirements。无需为此更换 Python |
| HTTP uploader 模式下 `mt5.feed_enabled` 读到 false | 桥不直连 DB 时无法读 admin 软开关；在目标机 `[redis] feed_enabled_override=true` 显式接管。不配置仍保持读 DB、失败关闭 |
| user-session 桥需要上报 Key 等机器环境变量 | 目标 env 配置 `WIN_RUNNER_MT5_BRIDGE` 包装脚本与 `WIN_TASK_MT5_BRIDGE` 交互计划任务；部署器通过任务启动并等待端口。任务必须以已登录桌面用户运行 |

### 10.1.1 为什么「宝塔 Windows 面板装不了 pgsql」（2026-12-08 读插件源码实证）

现象：面板 PostgreSQL管理器 点安装报**「操作系统版本获取失败或您的系统不在支持范围内」**，
或选高版本报「您选择的版本不支持您的系统，您的系统支持如下版本：11」。
根因在插件源码 `C:\BtSoft\panel\plugin\pgsql_manager\pgsql_manager_main.py`：

```python
# L535-557 get_system_version(): 读注册表 CurrentVersion 下的 ProductName + CurrentBuildNumber
#   → 正则 r'Windows\s+Server\s+(\d+)' 取年份，异常时 return None
# L568 硬编码白名单：
info = {'2025':['11'],'2022':['11'],'2019':['11','12','13','14','15'],
        '2016':['10','11','12','13','14','15'],'2012':['10','11','12']}
# L569-570 解析出的年份不在 info 里 → 报「操作系统版本获取失败或您的系统不在支持范围内」
# L571-572 选的版本不在 info[sys_ver] → 报「您选择的版本不支持您的系统…」
# L575 下载源：{public.get_url()}/win/pgsql/postgresql-<ver>-windows-x64.exe
```

三个叠加原因，**都不是服务器配置问题**：

| # | 原因 | 实证 |
|---|---|---|
| 1 | **白名单把 WS2022/WS2025 限死只能装 PG11** | winvm 实测 `ProductName=Windows Server 2025 Standard / build 26100` → 解析出 `2025` → 只允许 `['11']`；WS2022 同样只有 `['11']` |
| 2 | **下载源只有 11.9，官方根本没备 16.x** | 实测 `https://download.bt.cn/win/pgsql/postgresql-11.9-windows-x64.exe` → **200, 205895136 字节**；`postgresql-16.9-…` 与 `16.4-…` → **404**。官方论坛（2026-2）也确认「暂时 windows 下没有再增加更高的版本」，Linux 侧已到 18 |
| 3 | **「版本获取失败」是另一个独立分支** | `get_system_version()` 靠注册表 ProductName + 正则；`CurrentVersion=6.3` 这类异常取值或非 Server 产品名（如 Win10/11）→ 正则不匹配 → return None → 同样落进「不在支持范围内」这句报错。**WS2025 上 WMIC 已 MISSING**，靠 wmic 取版本的老脚本一律拿不到值 |

补充：官方论坛 2024-12 有 `pgsqlModel.py has no attribute 'main'` 的报障（面板 8.2.0 + PG管理器 V2.0，
WS2022/2025），属面板自身代码与插件版本不匹配的另一个坑，与白名单无关。

**对本项目的意义**：应用 schema 用了 `UNIQUE NULLS DISTINCT`（PG15+ 特性），即使面板肯装 PG11 也跑不了
alembic。WS2025 上的一切 PG 绕行（EDB 安装器 / 官方 binaries zip 预初始化 data）均已实证并**整体删除**——
唯一正解 = Windows Server 2019（白名单放行 15.1），版本硬门槛在 bootstrap -Plan 第一步就拦截。

### 10.2 部署后置步骤（2026-12-08）

1. **fin_mt5_* 表族由 alembic 建**（真源 `financial-api/app/db/mt5_ddl.py`）：
   `b8c9d0e1f2a5` 在加 `dashboard_visible` 前先幂等建表，`b5c6d7e8f9a0` 补建+校验。
   全新库实测 `alembic upgrade head` 一次通过（10 张 `fin_mt5_%` 表与全部索引），
   bootstrap 不再手工 init_tables.sql，也无需先部署桥。
2. API 首次部署后，宝塔 Python 项目 `service.json` 的 shell 仍是占位命令；改为真实 uvicorn 命令时
   **必须无 BOM UTF-8 写入**（见 §10.1 BOM 行），再经 schtasks 提权重启服务。
3. `deploy.env` 的 `SEED_ON_DEPLOY` 为空且 `.env` 已存在时不会自动 seed；手工在 package 目录用 venv python
   `-m app.db.seed`（注入 `SEED_ADMIN_PASSWORD`/`SEED_DEMO_PASSWORD`）补齐用户/配置/品种基础数据。
