# 远程开发

> **Category**: Guide

本地开发时直连远程服务器数据库/后端，无需在本地启动 PostgreSQL/Redis/后端服务。

## SSH 免密配置

已配置 `~/.ssh/config`，可直接用别名连接：

```bash
ssh serverA-win  # → administrator@204.12.234.50:22（当前服务器 A，Windows 生产机）
ssh serverB      # → root@103.100.211.12:3142
ssh serverC      # → root@177.4.41.137:22（2026-10-16 新增：云商学院）
```

> **2026-12-23 别名清理**：`121.41.44.216` 为历史测试机，其旧别名 `serverA` 与免密直连配置已从 `~/.ssh/config` 彻底移除；**当前服务器 A 唯一指向 Windows 生产机 `serverA-win`（204.12.234.50）**。禁止再使用 `serverA` 指代任何机器。

## 服务器信息

| | 服务器 A（Windows 生产） | 服务器 B | 服务器 C |
|---|---------|---------|---------|
| **别名** | `serverA-win` | `serverB` | `serverC` |
| **IP** | 204.12.234.50 | 103.100.211.12 | 177.4.41.137 |
| **SSH 端口 / 用户** | 22 / `administrator` | 3142 / `root` | 22 / `root` |
| **系统** | Windows Server 2022 + 宝塔 Windows | Ubuntu + 宝塔 | Debian 10 + 宝塔 |
| **域名** | `AI.feiyanea.com` | `www.deepquant.club` | `www.zhouchou.net` |
| **数据库** | 本机 PostgreSQL 19（库 `financial`） | quant_zc, quantdinger | quant_zc, quantdinger |
| **Redis** | 本机实例 | 本机实例（行情 / EA 单源 leader） | 远程指向服务器 B（WireGuard 隧道 10.10.0.2:6379） |
| **行情 WS** | 本机发布 | leader（唯一连 Finnhub WSS） | follower（读 B 的 Redis 分发，DB feed_enabled=false） |

> ★2026-12-23 服务器 A 别名统一：历史测试机 `121.41.44.216`（旧域名 `zhuochou.xyz`，已失效）原 `serverA` 别名已移除，不再作为服务器 A 登记；现役服务器 A 为 Windows 生产机 `serverA-win`（204.12.234.50），详见 [handover-serverA-win-2026-12-15.md](../handover-serverA-win-2026-12-15.md)。
>
> ★2026-10-19 Finnhub 行情单 key 约束：免费 key 仅允许极有限 WSS 连接，**同一把 key 上
> 多客户端互踢会触发 IP 级 429/403 惩罚（殃及 REST）**。规范：B 单 leader；C 的
> `fin_data_source_configs` 里 finnhub.feed_enabled 必须为 false（DB 优先于 .env）。
> quantdinger 的 XAUUSD 流与 financial 共用 key 会互踢，待换独立 key（用户 2026-10-19 拍板暂缓）。

## 远程开发启动命令

### financial-api（后端直连远程 DB）

```powershell
cd D:\Workspace\financial\financial-api
$env:ENV_FILE=".env.remoteA"; uv run uvicorn app.main:app --reload
$env:ENV_FILE=".env.remoteB"; uv run uvicorn app.main:app --reload
```

> 远程模式自动设为 `APP_ROLE=api`，不启动爬虫和实时推送，只读查询远程 DB。

### financial-web（C 端直连远程后端）

```powershell
cd D:\Workspace\financial\financial-web
pnpm dev:remoteA    # 连接服务器 A 后端
pnpm dev:remoteB    # 连接服务器 B 后端
```

### deepquant_vue（QuantDinger 前端直连远程后端）

```powershell
cd D:\Workspace\deep\deepquant_vue
pnpm dev:remoteA    # 连接服务器 A 的 QuantDinger 后端
pnpm dev:remoteB    # 连接服务器 B 的 QuantDinger 后端
```

## 配置文件清单

| 项目 | 文件 | 连接目标 |
|------|------|----------|
| financial-api | `.env.remoteB` | 103.100.211.12 PostgreSQL + Redis |
| financial-web | `.env.remoteB` | 103.100.211.12 /api + WebSocket |
| deepquant_vue | `.env.remoteB` | 103.100.211.12 /quant/api |

> `.env.remoteA` / `pnpm dev:remoteA` 原指向历史测试机 `121.41.44.216`，2026-12-23 起停止维护，不再使用；A 机（Windows 生产）走独立打包/发布脚本，不做本地直连远程 DB 开发。

## 服务器端 PostgreSQL 远程访问

首次使用需在服务器上配置 PostgreSQL 允许远程连接（SSH 到服务器执行）：

```bash
# 修改 postgresql.conf
PG_CONF=$(find /www/server/ -name "postgresql.conf" 2>/dev/null | head -1)
sed -i "s/^#listen_addresses.*/listen_addresses = '*'/" "$PG_CONF"

# 修改 pg_hba.conf
PG_HBA=$(find /www/server/ -name "pg_hba.conf" 2>/dev/null | head -1)
cat >> "$PG_HBA" << 'EOF'
host    all    all    0.0.0.0/0    md5
host    all    all    ::/0         md5
EOF

# 设置 root 密码
su - postgres -c "psql -c \"ALTER USER root WITH PASSWORD '$PG_PASSWORD';\""
su - postgres -c "psql -c \"GRANT ALL PRIVILEGES ON DATABASE quant_zc TO root;\""

# 重启
/etc/init.d/postgresql restart
# 远程开发如需连库：仅对你的办公 IP 在「云安全组」临时放行 5432，或优先用 SSH 隧道。
```
