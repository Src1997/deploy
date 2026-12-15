# financial 部署备注 — 特殊配置与调整指南（2026-10-23 定稿）

> 部署形态：宝塔全托管（B=深量 deepquant.club / C=卓筹商学院 zhouchou.net）。
> 常规操作走宝塔面板；本文只记**面板表达不了的特殊处理**和**改错了会炸的点**。
> 符合性自检：`BASE_DOMAIN=www.deepquant.club bash scripts/tools/check-deploy.sh`（40 项，B/C 通用）。

## 1. 站点与路由 conf（★最常调整）

| 站点（面板名） | conf 位置（B/C 相同） | 承载 |
|---|---|---|
| financial-web.local | `/www/server/panel/vhost/nginx/html_financial-web.local.conf` | `/` 行情社区前端 + `/api/`+`/api/ws` 反代 5001 + `/admin`、`/qd`、`/quant` 三组子路径 + `/mcp` + 生产域名（B: www.deepquant.club/deepquant.club/mail.deepquant.club；C: zhouchou.net/www.zhouchou.net/mail.zhouchou.net） |
| financial-admin.local | `/www/server/panel/vhost/nginx/html_financial-admin.local.conf` | 独立站点（备用；线上实际走 financial-web 的 /admin/ alias） |
| deepquant-web.local | `/www/server/panel/vhost/nginx/html_deepquant-web.local.conf` | deepquant 前端独立站点（/quant/ 的 alias 源） |
| official-site.local | `/www/server/panel/vhost/nginx/html_official-site.local.conf` | qd 渠道落地页（/qd/ 的 alias 源） |

- ★conf 文件名**必须带 `html_` 前缀**：面板对 html 类型站点的流量限制/网站日志/伪静态/SSL 一律按 `html_<站点名>.conf` 读取，无兜底（2026-10-23 实证）。工具箱 `baota-api.py fix_html_conf_naming` 会自愈。
- ★B 的 financial-web conf 是 80+443 **双 server 块**，server_name 相同属标准设计（勿"修复"）。
- 伪静态：`/www/server/panel/vhost/rewrite/html_<站点名>.conf`（面板"伪静态"编辑的就是它）。
- **调整方式**：面板 → 网站 → 站点设置 → 配置文件（保存自动 reload）；或 ssh 改后 `nginx -t && nginx -s reload`。
- 常用参数速查（都在 financial-web conf 内）：
  - `/api/` 反代目标：`proxy_pass http://127.0.0.1:5001/api/;`（端口对应 financial-api）
  - ws：`location /api/ws` 块内 `proxy_http_version 1.1; Upgrade/Connection 头`
  - 子路径静态源：`/admin/`→`alias .../financial-admin/dist;`、`/qd/`→official-site/dist、`/quant/`→deepquant/web/dist（deepquant 的 vite base=/quant/）
  - `/mcp`：`proxy_pass http://127.0.0.1:7800;` + **必须** `proxy_set_header Host 127.0.0.1:7800;`（FastMCP Host 校验）+ `proxy_buffering off;`
  - 无斜杠 301：`location = /admin { return 301 /admin/...; }` 三组
  - index.html 禁缓存：`/admin/` 与各 SPA 块内 `no-cache` 头

## 2. 后端与伴随服务

| 服务 | 托管 | 位置/参数 |
|---|---|---|
| financial-api（uvicorn :5001，绑 127.0.0.1） | 宝塔 Python 项目（面板可启停） | cmd/端口在面板项目配置；迁移命令 `alembic upgrade head`（TOML process.migrate），库内已到 mergepoint `m1g2h3i4j5k6` |
| financial-crawler / worker / streaming | 宝塔 supervisor 插件 | ini：`/www/server/panel/plugin/supervisor/profile/financial-*.ini`；**改 environment 后必须 `reread` + `update` 再 restart**（restart 不重读 ini） |
| 部署钩子 | legacy deploy_hook `scripts/deploy-python.sh` | 仅 financial-api 使用，迁移完成后退役；新项目勿模仿 |

- 手工重启 API（服务器上）：`eval "$(grep -E '^BAOTA_(PANEL_URL|API_KEY)=' /www/wwwroot/project/deploy.env.server-X)"; export BAOTA_PANEL_URL BAOTA_API_KEY; python3 /www/wwwroot/project/uploads/dist/channels/baota-api.py restart-python financial-api`
- ⚠️eval 提取的变量必须 `export` 才能传给 python 子进程。

## 3. 证书

- acme.sh 自动续签（`/root/.acme.sh/deepquant.club_ecc`（B）/ `zhouchou.net_ecc`（C）），reloadcmd 走四路同步（网站/面板/邮局/其余站点）。
- 证书落位：`/www/server/panel/vhost/cert/<站点或域名>/`（B=financial-web.local、C=www.zhouchou.net），conf 内 `ssl_certificate` 指向这里。
- ⚠️面板 SSL 页**只读查看，勿点"续签"**——会覆盖 acme.sh 链路。
- B 证书同步工具：`scripts/ops/06-fix-ssl-cert.sh`（bt-cert-sync.sh）。

## 4. 品牌双标（深量/卓筹）

- 品牌名存 DB：`fin_app_configs` 表 `brand.name`（B=深量科技，C=卓筹商学院）——改品牌改 DB，不是改前端。
- favicon：源码 `public/favicon-sl.ico`（深量）/`favicon-zc.ico`（卓筹），index.html 内联 domain→brand MAP 运行时选择（防闪烁）。
- 用户端浏览器 localStorage 可能缓存旧品牌 → Ctrl+F5。

## 5. 跨服务器约定

- C 的 Redis/行情：**不落本地库**，经 WireGuard（10.10.0.2）读 B 的 Redis 分发；B 的 Redis 已绑 `127.0.0.1 10.10.0.2`（`/www/server/redis/redis.conf`，改动需 `systemctl restart redis`）。
- C 端 MT5 数据：crontab 每 10 分钟 `/opt/sync-mt5.sh`（源自 ops/sync-mt5）。
- 防火墙：两台均为 ufw（面板「安全→防火墙」统一管理）；B 的 6379/5432 仅对家宽 IP + wg0 放行。
- ★B 的 51820/udp（WireGuard）已改为 **Anywhere 全放行**（2026-12-14）：此前按 peer IP 白名单，家宽动态 IP 一变就把本机 peer 的握手包拦掉（症状：本机 WG 服务 Running/接口 Connected，但 `wg show` 对端 handshake 停在断网时刻；抓包见握手包到达 eth0 却无响应）。WG 自带密钥认证，非法握手包由 wg0 静默丢弃，无需 IP 白名单。排障口诀：先 `ssh serverB wg show` 看 handshake 时间 → `tcpdump -ni any udp port 51820` 看包到没到 → 到达但不响应查 ufw。

## 6. 数据库迁移红线

- alembic 版本链含 mergepoint `m1g2h3i4j5k6`；**新迁移必须基于 mergepoint 之后**，否则多 head。
- 部署钩子失败禁止降级 warn——「新代码+旧 schema」中间态不可上线。
- ★**PG 15+ 新装机的 `public` schema 权限**（2026-12-14 VM 实证）：新版 PG 默认收回非 owner 对 `public` schema 的写权限，alembic 首次 `CREATE TABLE alembic_version` 报 `InsufficientPrivilege: permission denied for schema public`。修复：`su - postgres -c "psql -d <库名> -c 'ALTER SCHEMA public OWNER TO <部署用户>;'"`。待办：应固化进 ops/04-setup-server.sh 建库流程（Linux 脚本不在本次 Windows 变更中修改）。

## 7. MT5 两种部署模式（2026-12-15 明确隔离）

### 7.1 纯 Windows 服务器：DB 直写（A 机 `204.12.234.50`）

MT5 终端、桥、financial-api、PostgreSQL 同机时，**不使用**客户本地 HTTP ingest：

- `accounts_from_db=true`、`persist_to_db=true`、`uploader.enabled=false`、`reuse_session=false`。
- 账号密码以 `EA_MT5_PASSWORD_FERNET_KEY` 加密存 `fin_mt5_accounts`；API `.env` 与桥 `MT5_BRIDGE_FERNET_KEY` 必须同源，已有密文禁止轮换。
- 账号归属为 `remote_bridge`；`status=1`、`dashboard_visible=true`，用户归属 `active/visible/ingest_enabled=true`。
- 桥直接写快照、成交、持仓等表；不依赖 `accounts.json`、uploader token 或 `mt5-collector` 数据源 Key。
- `ea.default_login` 可指定默认账号；`ea.visible_logins=[]` 对匿名游客表示“未设置服务器白名单=全部活跃账号”，但登录用户无归属时的空集合仍表示无权限，二者不得混用。
- Windows 收敛入口：`scripts/ops/configure-mt5-server-db.ps1`；首次账号导入用 `mt5-bridge/scripts/migrate_password_encrypt.py --accounts-json ...`，详见 `docs/baota-win-manual.md` §9.1。

### 7.2 客户本地采集推送（collector → financial-api ingest，2026-12-14）

数据链：本机 MT5 终端 → mt5-local-collector（`D:\mt5-local-collector`，Windows-only，9099/health）→ HTTP push → financial-api `/api/mt5-collector/ingest`（接收端在 fin-api，**任何装了 financial-api 的机器都是潜在接收目标**）。

**双目标推送**：collector 已支持 `[uploader]` 主目标 + `[uploader_secondary]` 副目标双写（2026-12-14 新增，settings.py/collector_persist.py），payload 构建一次逐目标上报，任一失败不影响另一目标。现行配置：主=B 内网 `http://10.10.0.2:15001`（WireGuard 直达），副=VM `http://192.168.31.18:8081`。副目标 token 走环境变量 `MT5_BRIDGE_UPLOADER_SECONDARY_TOKEN`（主目标为 `MT5_BRIDGE_UPLOADER_TOKEN`）。

★**新机器部署 financial-api 后要接收采集推送的前置清单**（缺一步就是 401/500/403，2026-12-14 VM 逐步实证）：
1. **插上报令牌**：`fin_data_source_configs` 加行 `source='mt5-collector', config_key='api_key', config_value='mc_...', is_secret=true`（值与 collector 侧一致；401 = 令牌无效/缓存未刷）
2. **插服务账号**：ingest 鉴权命中预共享 key 后固定映射 `user_id='1'`（代码硬编码 `UPLOADER_KEY_USER_ID`），而 seed 用户 id 是 `seed_admin` 等字符串 → 必须在 `fin_users` 插 `id='1'` 行（如 `mt5-collector-svc`，admin 角色、密码占位不可登录），否则 bind 时 FK violation 500
3. **登记采集账号**：POST `/api/mt5-collector/bind-account`（Bearer 采集器 key），逐账号建 `fin_user_mt5_accounts` local_agent 归属行 + `fin_mt5_accounts` 占位行（403「不是当前用户的本地采集账号」= 缺这步）
4. **重启 financial-api**：鉴权配置走进程内 `app_config_cache`，DB 插值后必须重启（或调 invalidate）才生效
- 待办：1-4 应固化成 ops 脚本（如 `10-setup-mt5-receiver.sh`）。
