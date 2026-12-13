# 哪吒面板 · Koyeb 低配部署

容器化部署哪吒面板（dashboard + agent + nginx + cloudflared），自动备份到 GitHub，面板支持指定版本、可选自动更新、Argo 隧道。本公开版不含图片/音乐 API 服务。

镜像由 GitHub Actions 构建并推送到 GHCR（`ghcr.io/<owner>/<repo>:latest`），也可本地 `docker build -t nezha-koyeb .` 自行构建。

**目标配置：0.1 vCPU / 512MB RAM / 2GB SSD**（Koyeb 免费档），全栈按此调优，见文末「低配调优」。

> ⚠️ **首次安装完成后第一件事：进面板改密码**（默认 `admin/admin`）。
>
> ⚠️ **Cloudflare 侧必须同时打开 `gRPC` 和 `WebSockets`**，否则 Agent 离线、终端/文件管理无法使用。

---

# 第一部分 · 部署前准备

## 一、准备 GitHub 备份仓库

1. 新建一个 **Private** 仓库（如 `nezha-backup`）
2. 勾选 **Add a README file**
3. 记下仓库所有者和名称：
   - `GITHUB_REPO_OWNER` = GitHub 用户名
   - `GITHUB_REPO_NAME` = 仓库名（如 `nezha-backup`）

## 二、生成 GitHub Token

**Settings → Developer settings → Personal access tokens → Tokens (classic) → Generate new token (classic)**

- Expiration：**No expiration**
- 权限：✅ `repo`（必选，覆盖 Contents API 读写）

> Token 格式：`ghp_xxxxxxxxxxxx`，只显示一次，立刻复制保存。

## 三、创建 Cloudflare Tunnel

1. **Zero Trust → Networks → Tunnels → Create a tunnel → Cloudflared**
2. 复制 `eyJ` 开头的 Token → `ARGO_AUTH`
3. 记下面板域名 → `ARGO_DOMAIN`

## 四、准备环境变量

### 必需

| 变量 | 说明 |
|---|---|
| `ARGO_AUTH` | Cloudflare Tunnel Token |
| `ARGO_DOMAIN` | agent 连接地址 / SaaS 回退源 |
| `GITHUB_TOKEN` | 上一步生成的 PAT |
| `GITHUB_REPO_OWNER` | 备份仓库所有者 |
| `GITHUB_REPO_NAME` | 备份仓库名 |
| `ZIP_PASSWORD` | 备份加密密码（任意字符串） |

### 首次安装额外需要

| 变量 | 说明 |
|---|---|
| `NZ_UUID` | agent 唯一标识 在线生成：[UUID](https://www.uuidgenerator.net/) |

### 可选

| 变量 | 默认 | 说明 |
|---|---|---|
| `GITHUB_BRANCH` | `main` | 备份仓库分支 |
| `BACKUP_KEEP_COUNT` | `5` | 保留最近 N 个备份 |
| `TRANSFERS_KEEP_DAYS` | `7` | 备份中保留最近 N 天的流量记录 |
| `NZ_TLS` | `true` | agent TLS 开关 |
| `DASHBOARD_VERSION` | 空 | 留空 = latest，设值锁定版本。**线上锁定 `v2.2.10`**：面板高于此版本后假探针（短连接上报）会因 stream lease 失效，真探针不受影响，不要随便升 |

> **口诀：首次安装填 `NZ_UUID`；有备份什么都别管，恢复即用。**

---

# 第二部分 · 部署

## 五、部署容器

把上面所有环境变量配置到 Koyeb / Docker / 其他平台，启动容器。

## 六、启动流程

### 6.0 设计原则

| 服务 | 生命周期 | 原因 |
|---|---|---|
| nginx | **全程在线**，只启动一次 | 443 持续监听，面板/agent 流量都经它分流 |
| cloudflared | **全程在线**，只启动一次 | 隧道连接稳定，避免重连延迟 |
| dashboard | 启动 → 杀 → 恢复 → 重启 | 恢复数据前必须释放数据库 |
| agent | 数据恢复后再启动 | 用恢复后的 `config.yml` |

> **不做启动前清理**：容器是新实例，里面没有旧进程可杀。

### 6.1 分支判断

```
main()
  │
  ├─ 0/6 准备（架构检测）
  ├─ 1/6 环境变量检查
  ├─ 2/6 初始化 nginx / SSL（EC P-256 自签名证书 + nginx 配置）
  ├─ 3/6 下载 dashboard + agent（curl 下载、解压后删 zip、mv 原子覆盖）
  ├─ 4/6 启动 nginx + cloudflared（全程在线）
  ├─ 5/6 检查 GitHub 是否有 data-*.zip
  │     ├─ 无 → 首次安装模式
  │     └─ 有 → 常规启动模式
  └─ 6/6 按模式启动 dashboard + agent
        之后进入每小时循环：备份检查 + 每 6 小时更新检查
        + 进程资源快照 + 每分钟进程保活
```

### 6.2 首次安装（GitHub 无备份）

```
├─ start_dashboard            （初始化 data 目录）
├─ wait_dashboard             （轮询 8008 端口就绪，最长 120 秒）
├─ start_agent
│    ├─ config.yml 不存在
│    ├─ 从 data/config.yaml 读 agent_secret_key → client_secret
│    ├─ server = $ARGO_DOMAIN:443, uuid = $NZ_UUID
│    └─ 生成 config.yml，启动 agent
├─ 等待 50 秒                  （留时间进面板改默认密码 admin/admin）
├─ 自动触发 backup.sh ⚠️       （把初始状态上传 GitHub，建「有备份」状态）
└─ print_processes
```

**关键点**：
- 首次安装需要 `NZ_UUID`（这是唯一一次）
- 结束时**自动触发首次备份**，把 `data/` + `config.yml` 上传
- 备份成功后，下次启动进入「常规启动」分支，不需要 `NZ_UUID`

### 6.3 常规启动（GitHub 有备份）

```
├─ start_dashboard            （初始化 data）
├─ wait_dashboard             （轮询端口就绪）
├─ pkill dashboard            （释放数据库，nginx/cloudflared 仍在线）
├─ restore.sh
│    ├─ 下载最新备份（或 README 指定的备份）
│    ├─ 解压到临时目录
│    ├─ 恢复 /app/data/*
│    └─ 恢复 /app/config.yml
├─ start_dashboard            （加载恢复后的数据）
├─ wait_dashboard
├─ start_agent                （用恢复后的 config.yml；启动前强制
│                              skip_connection_count/skip_procs_count=true）
└─ print_processes
```

> 常规启动**不需要** `NZ_UUID`。实测全程约 11 秒（Koyeb Frankfurt）。

### 6.4 日志示例（常规启动，节选）

```
[STEP] ===== 5/6 检查 GitHub 备份 =====
[INFO] 检测到备份，进入常规启动模式

[STEP] ===== 6/6 常规启动（恢复数据） =====
[INFO] 启动 dashboard...
[ OK ] dashboard 启动完成
[INFO]     └─ 等待 dashboard 初始化...
[INFO] 停止 dashboard 释放数据库...
[ OK ] 已停止 dashboard
[INFO]         └─ 使用最新备份: data-2026-12-13-04-17-40.zip
[ OK ]     恢复完成 🎉
[INFO] 启动 dashboard...
[ OK ] dashboard 启动完成
[INFO]     └─ 使用现有 config.yml（从备份恢复）
[INFO] 启动 agent...
[ OK ] agent 启动完成
[ OK ] ===== 启动完成 (总耗时 11s) =====
[INFO]     └─ 跳过备份: 今日已备份或未到 4 点
[INFO]     └─ 已锁定版本 v2.2.10，跳过更新检查
[INFO] 进程资源快照 (PID %CPU RSS KB CMD):
        PID %CPU   RSS COMMAND
        148  1.6 58232 dashboard-linux
         50  1.2 39092 cloudflared-lin
```

之后每小时打一次进程资源快照；进程挂了保活循环每分钟检查并拉起，
日志里会出现「dashboard 挂了，重新拉起」之类的警告——没有这类警告
说明进程没崩，面板异常优先查 CPU 是否顶格。

---

# 第三部分 · 备份与恢复

## 七、备份结构

```
data-2026-09-18-02-30-00.zip
├── config.yml              ← agent 配置（含 client_secret + uuid）
└── data/
    ├── config.yaml         ← 面板配置（含 agent_secret_key）
    └── sqlite.db           ← 面板数据库
```

ZIP 使用 `ZIP_PASSWORD` 加密，上传到 GitHub 仓库根目录，通过 Contents API 管理。

## 八、首次安装自动触发备份 ⚠️

**首次安装完成后，脚本会自动执行一次 `backup.sh`，把当前初始状态上传到 GitHub 仓库。**

这一步很关键，它决定了后续所有启动的行为：

| 首次安装时的动作 | 结果 |
|---|---|
| dashboard 初始化 `data/config.yaml`（含随机 `agent_secret_key`） | ✅ 存入备份 |
| agent 用 `agent_secret_key` + `NZ_UUID` 生成 `config.yml` | ✅ 存入备份 |
| 整个初始状态打包上传 GitHub | ✅ 下次启动能直接恢复 |

**为什么重要**：

1. **建立「有备份」状态** —— 上传成功后，GitHub 仓库里就有了 `data-*.zip`。**下次容器重启或换机，就走常规启动分支**，不需要再设 `NZ_UUID`。
2. **保住 `agent_secret_key`** —— dashboard 初始化时生成的 `agent_secret_key` 是**随机值**，如果没备份下来，容器一旦重建，新面板会生成**新的** `agent_secret_key`，导致所有已注册的 agent 全部失联。
3. **免填 `NZ_UUID`** —— `NZ_UUID` 只在首次安装（仓库无备份）时用到。首次备份成功后，后续启动全靠备份恢复，环境变量可以全部删掉（除 `ARGO_*` 和 GitHub 相关）。

**如果首次备份失败**（GitHub Token 错误、网络问题、仓库权限不足）：

- 容器仍然运行，面板可用
- 但**下次重启会回到「首次安装」模式**，生成新的 `agent_secret_key`
- 所有已注册的 agent 会被面板视为「新机器」，需要重新添加
- **强烈建议**：首次安装后去 GitHub 确认仓库里有 `data-*.zip` 文件

> ⚠️ 手动重试：若首次自动备份因故失败，把 GitHub 仓库的 `README.md` 内容改为 `backup`，等最多 1 小时脚本会自动重试。

## 九、手动触发备份

将 GitHub 备份仓库中的 `README.md` 内容**全部替换**为：

```
backup
```

容器在下次检查（最多 1 小时）时会立即执行备份。

> ⚠️ 内容必须**只有** `backup` 6 个字符，不含空格、换行或其他字符。

## 十、指定恢复备份

将 GitHub 备份仓库中的 `README.md` 内容**全部替换**为要恢复的文件名：

```
data-2026-08-18-14-30-00.zip
```

重新部署容器时会恢复指定备份；如果该文件不存在，自动回退到最新备份。

> ⚠️ 内容必须**只有**文件名本身。

## 十一、备份触发逻辑

```
每小时执行一次
    │
    ├─ 自动备份检查（需要 GitHub 相关变量都设置）
    │    ├─ README 内容 = backup           → 触发备份（手动标记）
    │    ├─ 没有备份文件                   → 触发备份
    │    ├─ 最新备份日期 ≠ 今天 且 小时 ≥ 4 → 触发备份
    │    └─ 其它                           → 跳过
    │
    ├─ 版本更新检查（每 6 小时一次）
    │    ├─ DASHBOARD_VERSION 未设置 → 跑 renew.sh
    │    └─ DASHBOARD_VERSION 已设置 → 跳过（锁定版本，线上 v2.2.10）
    │
    ├─ 进程资源快照（ps %CPU/RSS，定位谁吃 CPU）
    │
    └─ 接下来 60 分钟：每分钟保活一次
         dashboard / agent / nginx / cloudflared
         谁挂了拉起谁（agent/cloudflared 只在应存在时拉起）
```

> 首次安装时，`main()` 流程结束时**直接调用一次 `backup.sh`**，不等 while 循环，保证初始状态立即上传。

## 十二、迁移 / 换机

从旧实例换到新实例（Koyeb 重建、搬家），行为等同于**常规启动**：

1. GitHub 有备份 → 走常规启动分支
2. 恢复 `data/` + `config.yml`
3. agent 用恢复的配置启动
4. **不需要** 设 `NZ_UUID`

只有**全新部署**（GitHub 完全没备份）才需要 `NZ_UUID`。首次安装会自动触发备份，之后所有启动都是常规模式。

---

# 第四部分 · 流量路径（线上实际配置）

所有流量都经 Cloudflare Tunnel 进容器内的 **nginx 443**，由 nginx 按路径分流：

```
浏览器 / agent
      │  https://面板域名/…        agent → ARGO_DOMAIN:443
      ▼
Cloudflare 边缘
      ▼
Cloudflare Tunnel（cloudflared, http2, ha-connections 2）
      │  面板域名规则 → https://localhost:443（TLS 自定义：不验证自签名证书）
      ▼
nginx 443（EC P-256 自签名证书，单 worker）
      ├─ /proto.NezhaService/*   → gRPC → dashboard:8008   （agent 上报）
      ├─ /api/v1/ws/*            → WebSocket → dashboard:8008（终端/文件/实时数据）
      └─ /                       → dashboard:8008          （面板页面/API）
```

要点：

- **Tunnel 里每个面板域名一条规则**，服务 URL 都是 `https://localhost:443`，
  TLS 设置里关掉证书验证（容器内是自签名证书）。
- **dashboard 上游不要开 nginx keepalive 池**：dashboard 会先关空闲连接，
  nginx 复用死连接直接 502，单 upstream 没有重试机会。
  2026-12-14 实测面板多数 502、API 全 200，去掉 keepalive 后 15/15 全 200。
- nginx 把真实 IP 通过 `nz-realip` / `CF-Connecting-IP` 头传给 dashboard。
- Cloudflare 侧（回退源域名）必须打开 **gRPC** 和 **WebSockets** 两个开关，
  与容器内 nginx 的 `grpc_pass` / Upgrade 配置是独立环节，缺一不可。

---

# 第五部分 · 项目结构

```
.
├── Dockerfile        # nginx:alpine 低配镜像
├── .dockerignore
└── file/
    ├── start.sh       # 入口：下载、启动、恢复、定时循环
    ├── backup.sh      # 备份：打包上传 GitHub
    ├── restore.sh     # 恢复：下载解压覆盖
    ├── restart.sh     # 重启 dashboard
    ├── renew.sh       # 检查更新 dashboard / agent
```

---

# 第六部分 · 常见问题

| 问题 | 解决办法 |
|---|---|
| **首次安装后 GitHub 仓库没出现备份** | 检查 4 个 GitHub 环境变量、`ZIP_PASSWORD` 是否正确，以及 Token 是否有 `repo` 权限；也可手动把 README 改为 `backup` 重试 |
| **首次备份失败导致重启后 agent 全部失联** | 说明 `agent_secret_key` 没被保存。重启后面板生成新的 secret，需要重新添加 agent；先手动触发备份再重启 |
| 面板打开但探针离线 | **Cloudflare 未开启 gRPC**：Cloudflare 控制台 → 选择域名（你的面板域名所在 zone）→ 网络 → 打开 gRPC 开关 |
| 面板打开但终端/文件管理连不上 | **Cloudflare 未开启 WebSockets**：同上位置，打开 WebSockets 开关 |
| 面板打开但 agent 离线 | 检查 `config.yml` 里的 `client_secret` 是否与 `data/config.yaml` 的 `agent_secret_key` 一致 |
| 恢复后 agent 没启动 | 检查备份里是否有 `config.yml`，或首次安装时是否设置了 `NZ_UUID` |
| 备份文件太大 | 减小 `TRANSFERS_KEEP_DAYS`（保留更少天数）或 `BACKUP_KEEP_COUNT` |
| GitHub 上传报文件太大 | 单文件 base64 后超过 47MB，需减小 `TRANSFERS_KEEP_DAYS` |
| 手动备份没触发 | README 内容必须**只有** `backup` |
| 指定恢复没生效 | README 内容必须**只有** `data-xxx.zip`，且该文件确实存在 |
| 面板版本没更新 | `DASHBOARD_VERSION` 已设置会锁定版本，改为留空即可跟随最新 |
| 面板间歇性 502 | 先看日志有没有「dashboard 挂了」：没有就是没崩。查 nginx dashboard 上游是否开了 keepalive 池（复用死连接会 502，必须关）；再看 Koyeb CPU 是否 100% 顶格和每小时的进程资源快照 |
| agent 连不上 | 确认 `ARGO_DOMAIN:443` 能经 Tunnel 到 nginx 443、Cloudflare 已开 gRPC、`config.yml` 的 `client_secret` 与面板 `agent_secret_key` 一致 |
| 面板打开慢（2–3 秒） | 0.1 核 CPU 顶格时的正常表现；看进程资源快照定位 CPU 大户，探针越多越明显 |

---

# 第七部分 · 关键说明

| 项 | 说明 |
|---|---|
| `NZ_UUID` | **仅首次安装需要**，有备份后从 `config.yml` 恢复 |
| **首次安装自动备份** | 首次安装结束时立即触发 `backup.sh`，建立「有备份」状态，之后所有启动都是常规模式 |
| 备份包中的 `config.yml` | **agent 配置的权威来源**，恢复后覆盖容器内的 |
| 备份保留天数 | 只影响 `transfers` 表（流量记录），其他表完整保留 |
| 存储方式 | GitHub 仓库根目录的 `data-*.zip` 文件，通过 Contents API 上传 |
| nginx 生命周期 | **全程在线**，只在启动时启一次，不随恢复流程重启 |
| cloudflared 生命周期 | **全程在线**，只在启动时启一次 |
| dashboard 生命周期 | 首次启动 → 常规启动时杀一次 → 恢复后重启 |
| **Cloudflare 网络开关** | **gRPC + WebSockets 都要打开**，缺一不可 |

## 相关文件

| 文件 | 用途 |
|---|---|
| `/app/data/config.yaml` | 面板配置，含 `agent_secret_key` |
| `/app/data/sqlite.db` | 面板数据库 |
| `/app/config.yml` | agent 配置，含 `client_secret` + `uuid` |

---

# 第八部分 · 低配调优 (0.1 vCPU / 512MB / 2GB)

| 项 | 做法 | 省什么 |
|---|---|---|
| 镜像底座 | `nginx:alpine` + apk 只装必需工具（去掉 wget，统一 curl） | 镜像压缩体积约 64MB → 27MB 起 |
| nginx | `worker_processes 1`（auto 会按宿主机核数起 worker）、连接 2048、dashboard 上游不用 keepalive 池（复用 dashboard 已关的空闲连接会 502）、proxy buffer 4×32k、gRPC buffer 128k、SSL session cache 1m、HTTP/2 流 128 | 内存；面板可用性 |
| nginx 日志 | `access_log off`，error 只记 warn | 磁盘（原 access.log 无上限增长）+ CPU |
| Go 进程内存上限 | dashboard `GOMEMLIMIT=320MiB`（GOGC 保持默认）、cloudflared 80MiB、agent 48MiB（后两者 `GOGC=50`）；`GOMAXPROCS` dashboard/cloudflared 2、agent 1（宿主机核数远超 0.1 配额，线程互抢） | 防 OOM；CPU |
| cloudflared | `--ha-connections 2`（默认 4）、`NO_AUTOUPDATE=true` | 连接/内存/CPU |
| agent 统计 | `skip_connection_count` / `skip_procs_count` 强制 true（恢复的 config.yml 启动时也会改） | 每 4 秒扫 /proc 的 CPU；代价：本机节点不显示连接数/进程数 |
| 自签名证书 | EC P-256 替代 RSA2048 | 生成瞬间完成，TLS 握手更省 CPU |
| 下载清理 | zip 解压后立即删除、解压到临时目录再 `mv` 原子覆盖 | 磁盘（原 zip 常驻 /tmp 约 39MB）；更新时不再 Text file busy |
| 启动等待 | 轮询 dashboard 端口就绪（最长 120 秒）替代固定 sleep 3 | 0.1 核初始化慢时 agent 读不到 secret 被跳过 |
| 备份 | `.backup` + 删旧 transfers + 只 VACUUM 一次（原两次全库重写）；zip `-1`（原 `-6`）；payload 流式 base64 生成 | CPU；内存（原 jq 把整份 base64 读进 RAM，大备份会 OOM）；磁盘少一份 .b64 副本 |
| 更新检查 | renew 每 6 小时一次（原每小时） | GitHub API 调用 + CPU；新版最多晚 6 小时 |
| 构建流水线 | 去 QEMU、浅克隆、GHA 层缓存；**先按 0.1 核/512MB 冒烟（面板 200）通过才推送 latest** | 构建时间；坏镜像不覆盖线上 |

内存实测（CI 冒烟，0.1 核/512MB 限额，面板刚就绪、无 agent/cloudflared）：容器总占用 37.6MiB（7.3%），其中 dashboard RSS 约 53MB、nginx 约 3MB。线上实测（2026-12-14，Koyeb Frankfurt，全部探针在线）：内存约 65%、CPU 100% 顶格、启动 11 秒、面板连测 15/15 全 200（1.6–3.3 秒）。瓶颈是 CPU 不是内存，每小时的进程资源快照就是为定位 CPU 大户留的。

磁盘预算：镜像实测 169MB + dashboard 87MB + agent 18MB + cloudflared 39MB + 数据/数据库增长，2GB 内主要变量是 `data/sqlite.db`（transfers 只在备份副本里清理，线上库会持续增长，定期看一眼大小）。

---

**安全提示**：Cloudflare Tunnel Token 属于敏感信息，不要在日志、截图或公开渠道泄露。首次安装完成后立即修改面板默认密码。
