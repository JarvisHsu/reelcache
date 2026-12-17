# Reelcache · 影仓

> 给 AList 用的**影视缓存仓**：把网盘里那些「大到不适合在线看」的片子，按需搬到本地，看完即走。
> 不占带宽、不被限速、断点续传、有网页控制台。

<p align="center">
  <img alt="license" src="https://img.shields.io/badge/license-MIT-blue.svg">
  <img alt="node" src="https://img.shields.io/badge/node-%E2%89%A518-brightgreen.svg">
  <img alt="platform" src="https://img.shields.io/badge/platform-Windows%20%7C%20PowerShell%205.1-lightgrey.svg">
  <img alt="deps" src="https://img.shields.io/badge/dependencies-0-success.svg">
</p>

**Reelcache** = **Reel**（胶片盘 / 影片）+ **Cache**（缓存）。中文名「影仓」。

> English: Reelcache is a self-hosted media cache manager for [AList](https://github.com/AlistGo/alist).
> It mirrors large video files from your cloud drives onto local disks on demand, with a
> resumable multi-connection engine, a web console, and a "keep it local while you watch" workflow.
> Status: **v0.1 (Windows engine)**. Linux engine is on the roadmap.

---

## 为什么要做这个

很多人的片库挂在网盘上（夸克 / 115 / 阿里云盘 …），由 AList 统一暴露。直接在线播放有两个坑：

1. **码率高的片子在网盘侧限速** —— 4K 原盘动辄 60–80 GB，在线看会持续吃带宽，还容易被降速。
2. **反复看同一部片子，每次都重新拉** —— 对网盘不友好，对自己也不友好。

于是思路很简单：**网盘是仓库，本地是缓存**。

```
         ┌─────────────┐        WebDAV / API / 直链        ┌──────────────┐
         │   网盘源     │ ───────────────────────────────▶ │  Reelcache   │
         │ (AList 挂载) │                                  │   下载引擎    │
         └─────────────┘                                  └──────┬───────┘
                                                                 │ 分块 / 稀疏文件 / 续传
                                                                 ▼
                                                          ┌──────────────┐
                                                          │ 本地缓存目录   │
                                                          │ (D: / E: …)  │
                                                          └──────┬───────┘
                                                                 │ AList 挂载为 /★本地缓存★
                                                                 ▼
                                                          ┌──────────────┐
                                                          │ 电视 / 播放器  │
                                                          └──────────────┘
```

关键取舍是：**只缓存「大到值得搬」的文件**。小文件在网盘上直接看就行，搬下来纯属浪费磁盘。

- 电影：单文件 **≥ 40 GB** 才进缓存列表
- 剧集：单集 **≥ 10 GB** 才进缓存列表

阈值都能在配置里改（见 [docs/configuration.md](docs/configuration.md)）。

---

## 它能做什么

| 能力 | 说明 |
|---|---|
| 🎬 **影视库视图** | 把 AList 里的目录按「作品 / 季 / 集」聚合，中文名自动识别，多季合并成一张卡 |
| 💾 **按体积准入** | 只显示值得缓存的作品，配 `≥40GB` / `≥10GB` 默认阈值 |
| ⚡ **多连接分块下载** | 16 路 Range 并发 + 稀疏预分配 + 每块独立进度文件，实测 **48 MB/s** |
| ⏸ **断点续传** | 进程被杀、断电、重启都不会丢进度，下一轮接着下 |
| 🖱 **一键播放** | 点集数格子直接打开本地副本，零等待 |
| 📥 **立即下载** | 排队里的任务可以强制马上开始，并跳过「低速自动中止」 |
| ❓ **排队有理由** | 每条排队任务都写明「为什么还没开始」：等空位 / 失败退避 / 已暂停 |
| 🧹 **自动清理** | 按保留天数 + 总容量上限回收，支持多盘 |
| 🚫 **取消即墓碑** | 取消过的片子不会因为重新加入片单就"复活"（除非你明确要） |
| 🖥 **零依赖** | 后端一个 `server.mjs`，前端一个 `index.html`，不要 `npm install` |

---

## 让 AI 帮你装（可选）

把这个仓库发给你的 AI 助手（WorkBuddy / Claude Code / Codex 等能读仓库、能执行命令的 AI），对它说：

> 帮我安装并初始化这个仓库，先读仓库里的 `AGENTS.md` 和 `skills/reelcache-setup/SKILL.md`。

AI 会按其中的安装向导 skill 完成：检查环境 → 启动控制台 → 通过白屏向导同款接口写配置 → 重建影片索引 → 运行 `doctor` 自检 → 可选安装后台下载守护。涉及密码、管理员权限或写入系统配置时它会先问你；不想把密码交给 AI，也可以让它只启动控制台，你自己在 `http://127.0.0.1:8088/setup` 页面填写。手工安装步骤仍然如下。

## 快速开始（Windows · 小白三步）

> 前提：电脑上已经装好并运行 **[AList](https://github.com/AlistGo/alist)**，且片源挂载（如夸克TV `/quark`）在 AList 里能看到文件。没有的话先到 AList 里添加并完成授权。

### 第 1 步：装 Node.js

下载安装 **Node.js 18 LTS 或更新版本**（<https://nodejs.org/zh-cn/download> ，选 Windows 安装包一路“下一步”）。Windows 10/11 自带 PowerShell 5.1；再准备一块放缓存的大磁盘（建议 ≥ 500 GB 空闲）。

### 第 2 步：下载仓库并启动控制台

```powershell
git clone https://github.com/JarvisHsu/reelcache.git D:\reelcache
```

打开 `D:\reelcache\scripts`，**双击 `start-console.cmd`**（这个黑窗口保持开着；不要直接在压缩包里点，请先解压/克隆）。

### 第 3 步：浏览器里的安装向导（白屏引导）

浏览器打开 `http://127.0.0.1:8088`。第一次访问会自动跳到 **安装向导** 页面，跟着点就行：

1. **连接 AList**：填地址（默认 `http://127.0.0.1:5244`）、管理员账号密码 → 点「测试连接并读取挂载」；
2. **选片源挂载**：点选网盘挂载（如 `/quark`），页面会检查能否列出文件；
3. **缓存目录与本地挂载**：填缓存目录（默认 `D:\MediaCache`，自动创建 `content/state/parts`）和本地挂载名（默认 `/★本地缓存★`）；AList 里没有该本地挂载时已默认勾选自动创建（Local 驱动指向缓存目录）；
4. 点「保存配置并进入控制台」。之后片库若为空，点标题右侧的 **「重建索引」**（首次也会自动建，进度显示在标题旁）；片库只显示“大到值得缓存”的：电影 ≥ 40 GB、剧集单集 ≥ 10 GB。

向导会以 **UTF-8 无 BOM** 写出 `alist.credentials.json`、`cache-config.json`（已存在的会先备份为 `.bak-时间`），不打印密码；已配置过时可再次访问 `http://127.0.0.1:8088/setup` 修改（密码留空表示不修改）。

> 想装成**开机自启的下载守护**（可选）：在管理员 PowerShell 里运行
> `powershell -ExecutionPolicy Bypass -File scripts\install-windows.ps1`
>
> 也可以改用命令行向导一次性完成（含装计划任务）：**双击 `setup-windows.cmd`** 按提示回车，支持非交互参数 `-HomeDir -AlistBase -AlistUser -AlistPassword -SourceMount -CacheMount -CacheRoot -CreateCacheMount -SkipInstall -NonInteractive`。
> 随时可双击 `scripts\doctor.cmd` 自检。

### 开始使用

1. 在「片库」里找到片子 → 点集数格子里的 `＋N` 或直接点未缓存的集 → 加入下载
2. 「正在准备」里能看到进度 / 速度 / ETA（并发上限默认 2 部，其余自动排队）
3. 下完变成绿色格子 → 点一下直接播放
4. 「详情」里可以暂停 / 取消 / 立即下载

**常见首跑问题**

| 现象 | 处理 |
|---|---|
| 片库一直为空 | 点片库页「重建索引」；仍为空双击 `scripts\doctor.cmd` 看 `/quark` 项。夸克TV 是两步授权：手机扫码确认后要在 AList 里把该存储“禁用→启用”，且**不要**在 AList 编辑页点“保存”（会清掉 `query_token`） |
| AList 报 `设备数超限` | 手机夸克 App →「登录设备管理」解绑旧 TV 设备后重试 |
| 向导报 AList 登录失败 | 确认 AList 已启动、地址/端口正确、账号是 AList 管理员 |
| 页面磁盘显示 0 GB | 用最新版（已优先对 `contentDir` 取空间）；仍为 0 则检查 `contentDir` 权限并跑 `doctor` |
| 控制台端口被占 | 设环境变量 `REELCACHE_PORT` 换端口后重启控制台 |

### 手工配置（不想用向导时）

复制 `examples\alist.credentials.example.json` → `alist.credentials.json`、`examples\cache-config.example.json` → `cache-config.json`，按环境改 `cacheRoot` / `contentDir` / `stateDir` / `alistBase` / `sourceMount` / `cacheMount`（完整字段见 [docs/configuration.md](docs/configuration.md)），再改凭据文件的 `BaseUrl` / `Username` / `Password`。两个 JSON 必须 UTF-8 无 BOM（不要用 `Set-Content -Encoding UTF8`）。AList 里需用 Local 驱动把 `contentDir` 挂载为 `cacheMount`（默认 `/★本地缓存★`）。

- 启动控制台：`node web\server.mjs`（或双击 `scripts\start-console.cmd`）
- 自检：`node scripts\doctor.mjs` 或双击 `scripts\doctor.cmd`
- 安装下载计划任务（管理员 PowerShell）：`powershell -ExecutionPolicy Bypass -File scripts\install-windows.ps1`
- 控制台环境变量：`REELCACHE_PORT`（默认 8088）、`REELCACHE_HOST`（默认 0.0.0.0）、`REELCACHE_HOME`（默认仓库根）、`REELCACHE_CONFIG`（默认 `<home>/cache-config.json`）、`REELCACHE_CREDENTIALS`（默认 `<home>/alist.credentials.json`）

---

## 接入 AList 的三条通道

Reelcache 不重新发明网盘访问，它复用 AList 提供的三条路：

| 通道 | 用途 | 说明 |
|---|---|---|
| **WebDAV**（`/dav/<路径>`） | 取文件大小 + 实际下载（首选） | 最快，支持 `Range`、`PROPFIND` |
| **AList REST API**（`/api/auth/login`、`/api/fs/get`） | 取大小、拿直链、列目录 | 当 WebDAV 解析不了某个目录时兜底 |
| **签名直链**（`raw_url`） | 兜底下载 | `fs/get` 返回的 CDN 直链，支持 Range；不需要 Basic Auth |

> 实测过一个真实坑：某些目录（名字里带 `...` 之类）**WebDAV 返回 404**，但 `/api/fs/get` 正常、
> `raw_url` 也能下。Reelcache 会自动降级，详见 [docs/troubleshooting.md](docs/troubleshooting.md)。

详细的接入配置、权限要求和自检脚本见 [docs/integration.md](docs/integration.md)。

---

## 架构

```
reelcache/
├── web/                     # 控制台（零依赖 Node）
│   ├── server.mjs           # HTTP + REST API + 状态聚合
│   ├── index.html           # 单文件前端（影视库 / 详情 / 队列）
│   ├── sw.js                # Service Worker（离线壳 + 版本自愈）
│   └── smoke-test.mjs       # 前端静态/运行自检
├── engine/                  # 下载引擎（PowerShell 5.1）
│   ├── cache-daemon.ps1     # 常驻调度器
│   ├── cache-cycle.ps1      # 编排：挑任务、拉起子进程
│   ├── cache-sync.ps1       # 单任务下载：分块 / 续传 / 全局限速
│   ├── cache-lib.ps1        # 公共库：配置、锁、AList、日志
│   ├── cache-cleanup.ps1    # 保留期 / 容量回收
│   └── cache-watchlist.ps1  # 片单维护
├── docs/                    # 架构 / 接入 / 配置 / 排障 / 路线图
├── examples/                # 配置与凭据模板
└── scripts/                 # 安装 & 运维脚本
```

设计细节（分块协议、轮次模型、锁、墓碑、状态机）见 [docs/architecture.md](docs/architecture.md)。

---

## 关键设计一览

- **稀疏预分配**：先把 `.part` 设成长度 = 文件总长，再按块写偏移，不会一上来吃掉 70 GB。
- **每块独立进度文件**：`.b<N>.done` 记录该块已写字节，进程重启后逐块续传。
- **轮次模型**：每个下载进程只跑一段（默认一整轮很长，但随时可被"立即下载/暂停/取消"打断），
  靠调度器反复拉起 —— 断电、崩溃、手动 kill 都能自然恢复。
- **并发上限两层**：`maxConcurrentTasks`（同时下几部）+ `maxConcurrentDownloads`（每部几路 Range）。
- **连接池上限**：脚本启动时会调高 .NET 的 `DefaultConnectionLimit`，否则 16 路会被压成 2 路（详见排障文档）。
- **片单 + 墓碑**：加入片单会自动撤销该路径的历史取消记录；取消则写墓碑，防止复活。
- **状态派生**：网页看到的「下载中 / 排队 / 退避」不是直接读磁盘状态，而是按实际字节数推导，
  避免编排未及时刷新导致"明明在下却显示排队"。

---

## 配置项速查

| 字段 | 默认 | 含义 |
|---|---|---|
| `cacheRoot` | `D:\MediaCache` | 缓存总目录 |
| `contentDir` | `<cacheRoot>\content` | 实际视频目录（要挂到 AList） |
| `stateDir` | `<cacheRoot>\state` | 状态、进度、日志 |
| `sourceMount` | `/media` | 网盘在 AList 里的挂载路径 |
| `cacheMount` | `/★本地缓存★` | 本地缓存在 AList 里的挂载名 |
| `maxConcurrentTasks` | `2` | 同时下载几部 |
| `maxConcurrentDownloads` | `16` | 每部几路 Range 并发 |
| `chunkMB` | `16` | 单次 Range 请求大小 |
| `minSpeedMbps` | `10` | 低于此速度本轮中止并退避 |
| `backoffMinutes` | `30` | 失败退避时间 |
| `maxCacheGB` | `400` | 缓存总容量上限 |
| `retentionDays` | `7` | 保留天数（按最近播放算） |
| `minFreeGB` | `5` | 磁盘至少保留多少空闲 |
| `localNameSuffix` | `【本地】` | 本地副本文件名后缀（用于区分源/缓存） |

完整说明：[docs/configuration.md](docs/configuration.md)。

---

## 常见问题

先看 [docs/troubleshooting.md](docs/troubleshooting.md)，里面都是在真实环境里踩过的坑：

- 明明 16 路并发，速度却只有 0.2 MB/s（`.NET DefaultConnectionLimit = 2`）
- 任务永远「排队中」，日志里每 10 秒一条「编排: 选中 1 部」
- 点「缓存全部」没反应（历史取消记录的墓碑在挡）
- 播放 `object not found`（本地文件名带后缀，但拼接 URL 时漏了）
- WebDAV 对某个目录 404

提 issue 请带上：`cache-config.json`（**去掉密码**）、`state/cache.log` 末尾 50 行、`node --version`。

---

## Roadmap

- [x] Windows 下载引擎（PowerShell）
- [x] Web 控制台 + 影视库视图
- [x] 多盘缓存 + 自动回收
- [ ] **Linux / macOS 引擎**（当前是 PowerShell，计划 Python 版）
- [ ] Docker 一键镜像
- [ ] 多用户 / 只读访客
- [ ] 字幕自动匹配与入库
- [ ] 播放进度回写（"看到哪"）

欢迎在 [Issues](https://github.com/JarvisHsu/reelcache/issues) 里认领。

---

## 贡献

见 [CONTRIBUTING.md](CONTRIBUTING.md)。安全相关请看 [SECURITY.md](SECURITY.md)。

## 许可证

[MIT](LICENSE) © 2026 JarvisHsu

## 致谢

- [AList](https://github.com/AlistGo/alist) —— 没有它就没有这套玩法的起点
- 所有在 issue 里贡献「我这里也这样」的踩坑者
