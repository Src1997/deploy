# CHANNEL-CONTRACT — 三通道统一动词契约 v2（native / baota / docker）

> **用途**：部署 = **kind × channel** 矩阵。
> **kind**（frontend / backend 按语言：python、java）= 组件类型，决定"做什么"
> （找包→备份→解压→.env→依赖→健康门的公共流程，见 `kind/`）；
> **channel**（baota / native / docker）= 运行载体，决定"落在哪、怎么跑"。
> **改任何通道行为前先读本文；新增通道必须完整实现全部动词并通过 L1 动词审计。**
> 配置 SSOT 是 `project-configs/<项目>/project.toml`（★v2 意图模型：
> 只声明 routes / process / companions，无任何通道字眼）；kind 打包契约见
> `KINDS-CONTRACT.md`，TOML 字段详解见 `PROJECT-TOML-GUIDE.md`，
> **各通道依赖包清单（用到哪些包/边界红线）见 `CHANNEL-DEPENDENCIES.md`**。

## 1. 通道选择与所有权（v2 核心原则）

```
DEPLOY_CHANNEL = native | baota | docker | win | baota-win     # deploy.env.<target> 或 --channel=
```

- **兼容**：未设置时 `BAOTA_MODE=1` → baota，否则 → native。
- **同机单通道**：一台服务器只落一种通道（用户 2026-10-22 定）。
  registry 强制：docker 与宝塔互斥告警；切换通道前先用 ops 清场脚本恢复初始状态。
- **★所有权彻底**：服务操作（重启/状态/日志/已部署探测）一律走通道动词——
  baota = 面板 API + 宝塔 supervisor，不碰 systemd/宿主 nginx；
  native = systemd + 宿主 nginx（generate-nginx 路由后端 `channel/native/nginx.sh`）；
  docker = docker/compose + 宿主 nginx 路由。
- **★win 通道（2026-11-13 新增；2026-11-25 退役，脚本归档 `archive/deploy-win.ps1`）**：Windows 目标机专用，**不走 bash 链路**——
  执行器为目标机上的 `deploy-win.ps1`（PowerShell 平行入口，与 deploy.sh 对称）。
  bash 侧 registry 仅做枚举校验与误配引导（Linux 目标配 win → exit 2 + 用法提示）。
  设计与实现细节：`docs/win-channel-design-2026-11-13.md`（D1 平行入口 / D9 双形态托管）。
- **★baota-win 通道（2026-11-25 新增，win 通道退役后唯一 Windows 通道）**：
  执行器为目标机上的 `deploy-win-baota.ps1`（win 执行器的宝塔化分叉，同 16 动词契约）。
  托管分叉：nginx 站点/反代 = 宝塔（脚本只校验不改写）；python hosting=service =
  宝塔 Python 项目 = 原生 Windows 服务 `python_site_<id>`（重启/状态直接操作该服务，
  与面板语义等价）；user-session 同 win（MT5 IPC）；**NSSM 已全部退役**。
  设计与落地：`docs/baota-win-redesign-2026-11-25.md`。

## 2. 通道注册（scripts/channel/registry.sh）

1. 解析 `DEPLOY_CHANNEL`（含 BAOTA_MODE 兼容映射）；
2. source `channel/<channel>/channel.sh` **恰好一个**；
3. **能力断言**：逐个检查 §3 动词，缺失即 fail-fast。

## 3. 通道动词（16 个，每通道必须同名实现）

| 动词 | 签名 | 语义 |
|----|----|----|
| `channel_name` | — | echo 通道名 |
| `channel_supported_kinds` | — | echo 支持的 kind |
| `channel_wants_host_venv` | — | echo 1/0：python 是否需要宿主 venv（docker=0） |
| `channel_routing_sync` | — | 路由全量收口（native/docker=generate-nginx；baota=拒绝，归面板） |
| `channel_frontend_prepare <id>` | 组件 id | 前置+解析目标目录并 **echo**（baota=建站+SSOT+反代）。DRY_RUN 安全 |
| `channel_frontend_preserve <id> <target>` | id+目标 | 清空前保存通道资产（baota=.user.ini） |
| `channel_frontend_restore <id> <target>` | id+目标 | 解压后还原（与 preserve 成对） |
| `channel_frontend_finalize <id> <target>` | id+目标 | 单组件路由收口（native/docker=nginx reload；baota=no-op） |
| `channel_python_install <id> <pkg_dir>` | id+目录 | 服务化安装（native=systemd 模板；docker=渲染 Dockerfile/compose；baota=no-op） |
| `channel_python_restart <id> <pkg_dir>` | id+目录 | 启动/重启（baota=ensure 项目+supervisor；native=SERVICES 逐个；docker=compose up） |
| `channel_java_install <id> <pkg_dir>` | id+目录 | 同上（java 版） |
| `channel_java_restart <id> <pkg_dir>` | id+目录 | 同上（java 版） |
| `channel_service_running <svc>` | 服务名 | exit 0=运行中（baota=supervisor；native=supervisor→systemd；docker=inspect） |
| `channel_service_restart <svc>` | 服务名 | 单服务重启 |
| `channel_status` | — | `--status` 输出（通道自己的视图） |
| `channel_logs <svc> <mode>` | 服务名+mode | `--logs`（mode: follow / N / error） |

## 4. 意图 → 通道翻译表（v2 灵魂）

| TOML 意图 | baota | native | docker | win（2026-11-13） | baota-win（2026-11-25） |
|----|----|----|----|----|----|
| `routes(type=root/static)` | 宝塔 HTML 站点 | generate-nginx location | 宿主 nginx 静态 | frontend kind=2026-11-18 落地：deploy_path 平铺直放（无路由单组件收口）；nginx.conf 由 bootstrap 脚本（assets/win/setup-nginx-frontend.ps1）按 routes 全量生成 | 宝塔站点根目录 = frontend deploy_path（M1 落地 fin.local）；脚本只校验站点/反代槽位，不改写 |
| `routes(type=proxy/websocket)` | 面板原生反代 CreateProxy | generate-nginx proxy | 宿主 nginx 代理 → 容器（host 网络，端口即宿主端口） | 同上（bootstrap nginx.conf 模板含 /api/ proxy + /api/ws websocket） | 宝塔反代槽位 `C:\BtSoft\nginx\conf\proxy\fin.local\api.conf`（M1 落地）；routing_sync 校验在位 |
| `process(port,cmd)` | 宝塔 Python/Java 项目（名=组件 id，cmd 自动拼 deploy_path 绝对路径） | systemd 单元 `<id>.service`（模板 assets/systemd/） | Dockerfile + compose（port 发布 127.0.0.1） | `cmd_win`（缺省回退 cmd，POSIX 路径在 Win 必错）→ 托管形态见下行 | 同 win 用 `cmd_win`；service 形态 = 宝塔 Python 项目（wrapper service.exe + service.json） |
| `process(hosting)` | —（宝塔项目即形态） | —（systemd 即形态） | —（容器即形态） | `service`=NSSM 服务（需管理员）/ `user-session`=用户会话后台进程（MT5 IPC 类，D9 勘误）缺省 service | `service`=宝塔 Python 项目 = 原生 Windows 服务 `python_site_<id>`（NSSM 退役）/ `user-session` 同 win（宝塔计划任务守护兜底）；缺省 service |
| `process(migrate)` | 部署时 venv 内执行 | 同左 | 镜像构建/启动时（预留） | ✅ 2026-11-18 落地：包内 venv 执行 + 首次部署自动 seed（密码 deploy.env SEED_*_PASSWORD 经 PS 进程环境注入） | 同 win（deploy-win-baota.ps1 沿用同链路） |
| `process(jar,jdk)`（java） | 宝塔 Java 项目 | systemd | 暂不支持 | 不支持 | 不支持 |
| `companions` | 宝塔 supervisor 程序 | systemd 单元 `<name>.service` | 预留 | user-session 后台进程（有 cmd 声明时） | 同 win |

## 5. 通道实现现状（2026-11-13 更新）

| 通道 | 目录 | 状态 | 说明 |
|----|----|----|----|
| **baota** | `channel/baota/`（channel.sh + baota_api.py） | ✅ 主力 | 全宝塔所有权：站点/反代/项目/supervisor/状态/日志 |
| **native** | `channel/native/`（channel.sh + nginx.sh） | ✅ 冻结维护 | systemd + generate-nginx；A/B 应急；hybrid supervisor 探测 |
| **docker** | `channel/docker/` | ⚠️ MVP | **定位（用户 2026-10-22 拍板）**：应用容器统一维护 + 宿主 nginx 收口路由 + PG/Redis 等基础设施宿主化——"需要别的包配合没问题"，宿主 nginx 是正式组成而非技术债。已试点 deepquant-backend 全绿；多容器/状态视图待验 |
| **win** | `archive/deploy-win.ps1`（已归档，2026-11-25 退役） | ⚠️ 已退役（2026-11-25） | NSSM 托管形态随宝塔化改造退役；winvm 已迁 baota-win（NSSM 零残留） |
| **baota-win** | `scripts/deploy-win-baota.ps1`（PowerShell 平行入口） | ✅ 现役（2026-11-25 落地；2026-12-08 新机重验证） | Windows 全栈通道：宝塔面板托管站点/反代/Redis/Python 项目（= 原生服务 python_site_<id>）**+ PostgreSQL（2026-12-08 起归宝塔：EDB PG16 装在 C:\BtSoft\pgsql\16，面板 PG 管理器 version.pl 接管）** + MT5 桥 user-session（宝塔计划任务守护）；env=deploy.env.server-baota-win；前置校验走面板 API（config/get_config + site/get_site_info）；新机初始化 scripts\ops\bootstrap-winvm.ps1；★面板 8.x Go 后端（Server 2025）：API 密钥重装即变（bootstrap 自动回填）、建站走 site/add_site（title/domains）、Python 环境管理器全是 PyPy（venv 基座固定系统 CPython）、面板 Windows PG 仅 11.9（应用需 15+ 故用 EDB 16）；全栈终验 6 服务/6 端口全绿 |

> **baota 可选生成式路由（d40862d，VM 预发）**：`BAOTA_NGINX_GENERATED=1` + `NGINX_LISTEN_PORT`
> 时，frontend_prepare 跳过面板建站/反代（目标=TOML deploy_path），finalize/routing_sync 走
> sync_nginx——generate-nginx 从 TOML 统一生成**单 vhost**，消灭 html_*.conf/port_*.conf 手工层。
> 未设开关时面板管理模式行为不变（B/C 现役即此模式）。

## 6. env 键

`DEPLOY_CHANNEL`；baota 另需 `BAOTA_PANEL_URL` / `BAOTA_API_KEY`（api.json 的
token 字段，★不是 key）/ `BAOTA_PYTHON` / `BAOTA_SUPERVISORCTL`；
面板 api.json `limit_addr` 必须含 127.0.0.1。

## 7. 新增通道核对清单

- [ ] `scripts/channel/<name>/channel.sh` 实现 §3 全部 16 动词
      （**win（已退役）/ baota-win 通道例外**：PowerShell 平行入口
      `archive/deploy-win.ps1` / `scripts/deploy-win-baota.ps1` 以同名函数实现 16 动词，
      详见 docs/win-channel-design-2026-11-13.md D1 与 docs/baota-win-redesign-2026-11-25.md
      ——目标机无 bash，registry.sh 对两者只做枚举校验与误配引导）
- [ ] `registry.sh` 通道表登记 + 互斥约束（如有）
- [ ] `config_loader.py` 若需新意图键：entry + bash-eval 两处同步
      （win 已加：`process.cmd_win` → cmdWin / `process.hosting` → hosting）
- [ ] `tests/run-all.sh` 第 9 项自动覆盖动词审计（baota-win：扫描 deploy-win-baota.ps1 同名函数）
- [ ] 本文件 §5 更新；真机单组件试点后再标 ✅
