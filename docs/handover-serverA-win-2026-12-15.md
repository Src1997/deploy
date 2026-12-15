# serverA-win 交接记录（2026-12-15）

> 2026-12-15 13:45 更新：fin 三件、正式域名登记与 MT5 服务器 DB 直写模式已验收。本文不保存明文密码、面板 Token、Fernet key 或 MT5 密码；真实值见本机 `deploy.env.serverA-win`（已被 `.gitignore` 忽略）及 A 机受控文件。

## 一、部署范围

用户明确：A 机只部署以下组件，**不部署 official-site/qd、deepquant/qb 等外部跳转项目，也不配置 `/qd/`**。

- `financial-api`
- `financial-web`
- `financial-admin`
- `mt5-bridge` 采集端（fin 账号/行情功能依赖）

## 二、服务器与路径

| 项 | 当前状态/位置 |
|---|---|
| 系统 | Windows Server 2022 build 20348，32GB，主机名 `WIN-L3OQCKM6FUM` |
| 公网 | `204.12.234.50`，SSH 别名 `serverA-win`，公钥免密 |
| 宝塔 | `D:\BtSoft`，面板 `127.0.0.1:8888`，modern-go 适配器；Token 从 A 机 `D:\BtSoft\panel\config\api.json` 或受控 env 获取 |
| PostgreSQL | EDB PG19，`D:\Program Files\PostgreSQL\19`，服务 `postgresql-x64-19`；库 `quant_zc` |
| Redis | 宝塔自带，`127.0.0.1:6379`，仅本机监听；实测需要认证，密码见受控 env（`REDIS_PASSWORD`） |
| Python | 官方 CPython **3.13.11**，`C:\Python313\python.exe`；API/桥 venv 均已验证，无需更换 3.13.11。面板 3.15.3 不作为部署基座 |
| 部署根 | `C:\deploy`（脚本、project-configs、configs、dist/packages、目标 env） |
| 业务根 | `C:\wwwroot\project` |
| C 端站点 | 宝塔 **HTML 项目** id=2 `fin.local`，`project_type=html`，备注 `financial-web`，root 为 `financial-web/dist`；它是 **Vue 前端纯静态站，不是 PHP 应用**，PHP handler 已移除 |
| admin 站点 | 宝塔 **HTML 项目** id=4 `financial-admin.local`，`project_type=html`，备注 `financial-admin`，root 为 `financial-admin/dist`；同为 **Vue 前端纯静态站**，正式入口 `/admin/`（构建 base=/admin/） |
| API 项目 | 宝塔 Python 项目 `financial-api`（不是 PHP 站点），服务 `python_site_financial-api`；Nginx 只通过 C 端 `/api/`、`/api/ws` 反代 5001 |
| MT5 终端 | `C:\Program Files\MetaTrader 5\terminal64.exe`，运行于 Administrator 桌面会话 |
| MT5 桥 | `C:\wwwroot\project\mt5-bridge\package`，`127.0.0.1:9099`，服务器 DB 模式 |

公网 IP 原与 `default.com` 默认站冲突。已保留默认站 `default.com`，仅移除其 `204.12.234.50` 别名，由 fin 站点接管该 IP。

## 三、验收结果

- `GET http://204.12.234.50/api/health` → 200：`{"status":"ok","app":"financial-api","database":"ok"}`。
- `/`、`/ea-dashboard`、`/resources` 及其他 history 深链路 → 200 C 端入口；`/admin/` 与 `/admin/login` → 200，`Financial Admin`；实测 admin JS/CSS 资源均 200。
- 正式域名 `AI.feiyanea.com` 已登记到面板与 Nginx；**DNS 尚未解析，未申请 HTTPS**。过渡期保留 `fin.local` 与公网 IP。
- detailed health：Redis `ok`、arq `workerAlive=true`、EA feed `ok`；streaming 按 `APP_ROLE=api` 设计不运行。
- API 的 uvicorn 由 `python_site_financial-api` 服务承载；arq worker 由 `win-worker-guard.ps1` 守护，不以 Windows 服务状态作为唯一判据。
- MT5 两个账号 `26072518`、`861125`（券商 `NovquanMarkets-Trade`）均绑定 `seed_admin`，`channel=remote_bridge`、`status=active`、`ingest_enabled=true`、`visible=true`；`fin_mt5_accounts.status=1`、`dashboard_visible=true`，密码为 Fernet 密文。
- 桥 `/health`：`accountsFromDb=true`、`dbPersistEnabled=true`、`uploaderEnabled=false`、`reuseSession=false`、`mt5Initialized=true`，`lastError` 为空；两账号均有持续快照/成交数据。
- 匿名 `/api/ea-account/summaries` 与大屏 `accountList` 均返回 2 个账号；默认 `ea.default_login=861125`，匿名展示为掩码 `86****25`。
- 已停用 `deepquant-promo`、`quant-directory-feed`、相关首页区块、9 条 deepquant.club 广告、`quant-trading` 导航及 `/qd/` 页脚 `quantExplained`；站内 EA/策略/指标/资源/学习保留。
- `ea.api_base_url=http://127.0.0.1:9099` 保留给 C 端添加/验证 MT5 账号；它不是历史 HTTP 上报开关。

## 四、MT5 运维入口

| 项 | 入口 |
|---|---|
| 终端登录自启 | 计划任务 `MT5TerminalA` |
| 桥交互登录自启 | 计划任务 `MT5BridgeA`，必须以已登录 Administrator 运行 |
| 5 分钟守护 | `MT5BridgeAGuard`，检查 9099，未监听则拉起 |
| 启动包装 | 任务直接调用 `C:\deploy\scripts\win-mt5-bridge-runner.ps1`；从受控 env 注入 PG/Fernet/Redis 密钥，不再注入 uploader token |
| 控制台日志 | `C:\deploy\mt5-bridge-console.log` |
| 机器资产 | 桥 `config\config.ini`（不含 DB 密码/Fernet key），不进发布包；服务器模式不读取 `accounts.json` |
| 已清理旧模式 | 一次性 `accounts.json` 在确认 DB 密文与采集成功后已删除，未保留明文归档；`mt5-uploader-token.txt`、旧 uploader runner 备份与 `mt5-collector/api_key:seed_admin` 均已删除 |

**Administrator 必须保持桌面登录。** RDP 可以断开，但不要注销；SYSTEM 会话无法可靠使用当前 MT5 IPC。

通用部署器已支持目标 env：

```dotenv
WIN_TASK_MT5_BRIDGE=MT5BridgeA
```

实测 `deploy-win-baota.ps1 mt5-bridge -RestartOnly -Target serverA-win -Yes` 可通过 `MT5BridgeA` 重启，9099 健康检查返回 200。

## 五、本次工具箱修复（未 commit）

- 面板/nginx/PG/Python 路径不再固定 C 盘：`BT_SOFT_ROOT`、`BT_NGINX_CONF`、`PG_ROOT`、`WIN_PYTHON` 优先，缺省时从 `btPanel` 服务路径、`config.json setup_path`、nginx conf 和固定磁盘解析。
- 远端 `configs/` 自动创建；首次部署缺 `.env` 模板时在 pip 前 fail-loud。
- 宝塔 Python 项目部署时同步真实 `cmd_win` 到 `service.json` 并校正 `DIR`，不再遗留占位 `sleep(3600)`。
- 健康检查改为有界 HttpWebRequest（12 次 ×5s）；服务停止/启动增加 10s 边界；部署锁最长等待 20 分钟且不抢占新鲜锁。
- worker 守护路径不再固定 `C:\deploy` 和 C 盘 wwwroot；优先从 API `service.json` 的 `DIR` 解析。
- 面板探测可区分参数错误与 Invalid action/404；PS5.1 中文脚本统一 UTF-8 BOM。
- `.gitignore` 改为忽略 `deploy.env.server*`（兼容 `serverA-win`），并保留 `deploy.env.example`。
- MT5：`numpy==2.2.6` 修复 Server 2022 上 numpy 2.5.5 DLL 初始化失败；HTTP 上报模式新增 `[redis] feed_enabled_override`，解决不直连 DB 时行情软开关无法读取的问题。

验证：deploy L1 九项全部通过；修改的 PowerShell 脚本语法检查通过；桥 `ruff check` 与 `ruff format --check` 通过。

## 六、凭据获取

- 面板 Token：A 机 `D:\BtSoft\panel\config\api.json`。
- PG/Redis/seed 密码：本机 `deploy.env.serverA-win` 与 A 机 `C:\deploy\deploy.env.serverA-win`；文件 ACL 仅 SYSTEM/Administrators/Administrator。
- MT5 账号密码：只以 Fernet 密文存于 `fin_mt5_accounts.password`；解密 key 由 API `.env` 与 A 机受控 `deploy.env.serverA-win` 共同保存，两处必须一致，已有密文后禁止轮换。首次迁移来源是一次性 `accounts.json`，迁移后已移出桥配置；本地客户采集器源文件不属于 A 机服务器方案。
- seed 管理员账号为 `admin`，密码由受控 env 的 `SEED_ADMIN_PASSWORD` 注入。

### 6.1 平台账号级别与当前口令来源（2026-12-15 实测）

> 不在本文/聊天/提交中保存真实口令。以下 6 个本地账号均为 `active`，已逐个用密码哈希验证与受控配置匹配，且均**不是** `123456`。seed 对已存在账号默认不改密码、不改 role；强制按 env 重置需显式设置 `SEED_RESET_PASSWORDS=1` 后重跑 seed。

| 账号 | 实际角色/类型 | 用途/归属 | 当前密码来源 |
|---|---|---|---|
| `admin` | `admin` / member | 后台管理员；绑定两个 MT5 账号 | `SEED_ADMIN_PASSWORD` |
| `agent_test` | `trader` / **agent**，代理码 `AGTEST01` | 演示代理 | 未设 `SEED_AGENT_PASSWORD`，跟随 `SEED_DEMO_PASSWORD` |
| `demo` | `trader` / member | 演示会员，`agent_id=seed_agent_test` | `SEED_DEMO_PASSWORD` |
| `viewer_test` | `viewer` / member | 只读/观察者权限测试 | 未设 `SEED_TEST_PASSWORD`，跟随 `SEED_DEMO_PASSWORD` |
| `analyst_test` | `analyst` / member | 分析师权限测试 | 同上 |
| `newuser_test` | `trader` / member | 无 MT5 绑定的空态测试 | 同上 |

- `super_admin` 是独立 RBAC 角色，拥有 `role.manage`、`price.write`、`refund.execute`、`order.compensate` 等更高权限；当前 `fin_users` 中没有该角色的实号。
- 会员等级不是登录账号：共 8 级（注册会员、白银、黄金、铂金、钻石、尊享、至尊、合伙人），等级费用/服务费率在 `fin_member_levels`，可由后台调整；不存在“每级一套默认账号密码”。
- 后台“用户管理 → 重置密码”当前按源码约定把临时密码固定为 `123456`（`app/domains/auth/admin_router.py`，2026-11-18 指令），并标记 `password_changed_at`；这与 seed 初始密码是两回事，重置后应立即让用户修改。
- 宝塔面板登录名：`t88yIQnt`；密码只有哈希/盐，无法反查。遗忘时在 A 机管理员 PowerShell 执行 `cd D:\BtSoft\panel; C:\Python313\python.exe tools.py panel` 按提示重置（不要把新密码写入 Git/文档）。
- PostgreSQL：业务连接用户 `root`、数据库 `quant_zc`，密码见受控 env `POSTGRES_PASSWORD`/`PG_PASSWORD`；PostgreSQL 超级用户为 `postgres`，其密码见 `PG_PASSWORD` 或安装时受控记录。
- Redis：`127.0.0.1:6379`，需要认证，密码见 `REDIS_PASSWORD`（已实测通过）。
- Windows/MT5 运行账户：`Administrator`；RDP/系统密码不在项目 env 中，由服务器资产保管。MT5 交易账号 `26072518`、`861125` 的密码是券商交易密码，以 Fernet 密文存于 `fin_mt5_accounts`，不是平台登录密码；需要时应通过受控解密流程或券商终端重置。

## 七、后续事项

1. DNS 将 `AI.feiyanea.com` A 记录指向 `204.12.234.50` 并确认公网 80 可达后，再申请/配置 HTTPS；当前不要申请 Let's Encrypt，也不能声称域名已公网解析。
2. Linux `scripts/ops/04-setup-server.sh` 按隔离约束保持原样。PG15+ 新库若出现 `permission denied for schema public`，仍按 `project-configs/financial/DEPLOY-NOTES.md` 的手工 SQL 处理，不把该改动混入本次 Windows 变更。
3. 历史服务器：serverB 为 deepquant.club 生产；vmtest 为试验环境；本地 Windows MT5 collector 是**客户本地 HTTP ingest 模式**，与 A 机服务器 DB 直写模式严格分开，不把 A 的 `remote_bridge`/Fernet 配置复制到客户机。
4. 若需恢复本次隐藏的运营位，由 admin 或数据库按需启用对应记录；不要重新启用指向已下线 `/qd/` 的兜底入口。
