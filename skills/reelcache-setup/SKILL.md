---
name: reelcache-setup
description: 帮用户在本机（Windows）从零安装、初始化、重新配置或排查 Reelcache（影仓）媒体缓存器。当用户说“帮我安装/部署/配置/初始化 Reelcache/影仓”“仓库发给你了，帮我装起来”“片库为空 / 下载不动 / AList 连不上 / 磁盘显示 0 GB”时使用。覆盖环境检查、启动控制台、调用白屏向导同款 API 写配置、校验片源与本地缓存挂载、重建影片索引、可选安装后台下载守护与 doctor 自检。
---

# Reelcache（影仓）· AI 安装与初始化向导

你正在帮用户把 Reelcache 装到他的 **Windows** 电脑上。目标：尽量少让用户动手，替他完成配置并验证到“可以打开片库、能开始缓存”的状态。

平台边界：v0.1 的下载引擎是 Windows + PowerShell 5.1；若用户机器不是 Windows，直接说明当前版本仅支持 Windows，不要硬装。

## 铁律（任何一步都不能违反）

1. **密码不外泄**：不打印、不回显密码，不把密码写进 README、日志、提交信息或回复；描述输入时用 `<密码>` 占位。配置写入交给 `/api/setup/apply`，由它落盘到 `alist.credentials.json`（UTF-8 无 BOM）。
2. **不删用户文件**：不做递归删除、不清空目录；需要清理时先问用户并走系统回收站。覆盖配置前必须备份（`/api/setup/apply` 会自动写 `.bak-时间`）。
3. **不改网络与系统**：不动 IP、网卡、DNS、防火墙、系统服务。只允许安装本仓库自己的计划任务，且**必须先征得用户同意**。
4. **管理员操作先确认**：需要 UAC/管理员权限时先说明要做什么、为什么、如何回退，得到同意再执行。
5. **只做被要求的事**：不擅自改缓存上限、阈值、清理策略；不擅自杀掉用户已开的控制台进程。
6. **编码**：配置/凭据 JSON 必须 UTF-8 **无 BOM**；仓库 `.ps1` 必须 UTF-8 **with BOM**。
7. **不提交私密文件**：`alist.credentials.json`、`cache-config.json` 被 `.gitignore` 忽略，绝不要 `git add -f`。

## 输入清单（一次问清，带默认值）

先问清楚下面几项（能自动检测的自动检测，别让用户重复输入）：

1. **AList 地址与管理员账号**：默认 `http://127.0.0.1:5244` / `admin`；密码需要用户提供，或采用下面的“方式 B”让用户自己在网页里填。
2. **片源挂载**：网盘在 AList 里的挂载路径，通常如 `/quark`。用户不知道时，登录 AList 后列出存储让用户选（`/api/setup/test-alist` 会返回挂载列表）。
3. **缓存目录**：默认 `D:\MediaCache`（不要用磁盘根目录）；确认所在盘剩余空间（建议 ≥ 500 GB，至少几十 GB）；会自动创建 `content/`、`state/`、`parts/`。
4. **本地缓存挂载名**：默认 `/★本地缓存★`。若用户的电视/WebDAV 客户端对非 ASCII 名称不友好，改用 `/local-cache`。
5. **AList 里还没有这个本地挂载时，是否允许自动创建**：默认允许（Local 驱动指向 `<缓存目录>\content`）。
6. **是否现在安装后台下载守护**：推荐安装（需要一次管理员权限/UAC）；不装也能先用，但队列里的任务不会自动持续下载，只能逐部“立即下载”，且重启电脑后不会自动运行。

## 第 0 步：环境检查（只读）

在仓库根目录（下称 `$REPO`，含 `web\server.mjs`、`scripts\doctor.mjs`）执行/确认：

- `node --version` → 必须 **v18 或更高**。没有 Node：告诉用户去安装 Node.js 18/20/22 LTS（Windows 安装包），装完重开终端；不要擅自全局安装软件。
- PowerShell 5.1 可用（Windows 10/11 自带）。
- AList 可达：请求 `<alistBase>/ping`，返回 `pong`。连不上先让用户启动 AList 或确认端口/地址，不要把“AList 地址”写成电视视角的地址（必须本机可访问）。
- 8088 端口是否被占用（`Get-NetTCPConnection -LocalPort 8088`）。被占用可改用环境变量 `REELCACHE_PORT=<端口>`，后续所有请求与 `doctor` 都用该端口。
- 是否已有配置：`cache-config.json`、`alist.credentials.json`（默认在 `$REPO`；若设置了 `REELCACHE_HOME` 则在 `$REELCACHE_HOME`）。

## 第 1 步：启动控制台（后台常驻）

在 `$REPO` 后台启动（不要占住当前终端）：

```powershell
node web\server.mjs
```

- 默认监听 `0.0.0.0:8088`；可用 `REELCACHE_PORT` / `REELCACHE_HOST` / `REELCACHE_HOME` / `REELCACHE_CONFIG` / `REELCACHE_CREDENTIALS` 调整。
- 启动后探测 `GET http://127.0.0.1:<端口>/api/build` 或 `GET /api/setup/status`，确认 200。
- 若已有的控制台已经在跑（`/api/state` 200），直接复用，**不要**再起第二个把端口顶掉。

> 没有配置文件也能启动：访问 `/` 会自动跳到 `/setup` 白屏向导；`/api/setup/*` 始终可用。

## 第 2 步：写配置（二选一；优先方式 A）

### 方式 A（推荐）：直接调用白屏向导同款 API

所有接口都在控制台地址下，JSON 请求/响应。

**1）查看当前状态**

```http
GET /api/setup/status
```

返回：`{ok, configured, missing:[], errors:[], values:{cacheRoot,contentDir,stateDir,alistBase,sourceMount,cacheMount,alistLog}, alistUser, platform, node}`。  
若 `configured=true`，说明已有配置；用户只是要改某项时再往下走（apply 会自动备份旧文件）。

**2）测试 AList 连接并列出挂载**

```http
POST /api/setup/test-alist
Content-Type: application/json

{
  "baseUrl": "http://127.0.0.1:5244",
  "username": "admin",
  "password": "<密码>",
  "sourceMount": "/quark"
}
```

返回：`{ok:true, baseUrl, storages:[{id,mount_path,driver,status,disabled,root_folder_path}], source:{ok:true,count:N} 或 {ok:false,error,hint}}`；登录失败返回 `{ok:false,error}`。

- 先不带 `sourceMount`（或带用户猜的）调用一次拿到 `storages`；从里面找网盘驱动（如 `QuarkTV`）的挂载让用户确认。
- 拿到片源后带上 `sourceMount` 再测一次，确认 `source.ok===true`（能列出文件）。
- `disabled=true` 或 `status` 异常的挂载不可用，告诉用户在 AList 里修复。
- 若之前已保存过凭据、且 `baseUrl`/`username` 不变，可省略 `password`（会复用已存密码）；**不要**为了省略密码去把密码读出来打印。

**3）保存配置**

```http
POST /api/setup/apply
Content-Type: application/json

{
  "baseUrl": "http://127.0.0.1:5244",
  "username": "admin",
  "password": "<密码>",
  "sourceMount": "/quark",
  "cacheMount": "/★本地缓存★",
  "cacheRoot": "D:\\MediaCache",
  "createCacheMount": true
}
```

它会：创建缓存目录及 `content/state/parts` → 登录 AList → 校验片源挂载可列出文件 → 检查/按需创建 Local 驱动的本地缓存挂载 → 校验存在时其根目录等于 `<cacheRoot>\content` → 备份旧配置 → 写出 UTF-8 无 BOM 的 `alist.credentials.json` 与 `cache-config.json` → 当前控制台进程立即生效（无需重启）。

返回处理：

- `{ok:true, configured:true, values:{...}, createdCacheMount}` → 成功，进入第 3 步。
- `{ok:false, needCacheMount:true}` → AList 里没有该本地挂载；用户同意自动创建时把 `createCacheMount` 设为 `true` 重发；否则请用户在 AList 里添加 Local 存储（挂载路径 = `cacheMount`，根文件夹 = `<cacheRoot>\content`）后重试。
- `{ok:false, error}` → 按错误处理（如 AList 登录失败、片源读不出、目录不可写、挂载名被别的驱动占用）。修好后重试，不要编造成功。

### 方式 B：用户不愿意把密码交给 AI

启动控制台后，让用户用浏览器打开：

- 本机：`http://127.0.0.1:8088/setup`；局域网：`http://<本机IP>:8088/setup`

页面会引导三步：连接 AList → 选片源挂载 → 选缓存目录/本地挂载并保存。用户完成后，你请求 `GET /api/setup/status` 确认 `configured:true`，然后继续第 3 步验证。

## 第 3 步：验证（必须做，不能跳）

1. **重建并等待影片索引**

```http
POST /api/search/rebuild
```

轮询 `GET /api/index/status`（每 3–5 秒，最多等 ~10 分钟）。返回字段：`indexing`、`progress:{dirs,found,error}`、`videos`、`entries`、`builtAt`。  
当 `indexing=false` 且 `videos>0` 即成功；`progress.error` 非空或长时间 0 时按排障处理。

2. **确认片库非空**

```http
GET /api/library?limit=5
```

返回 `ok:true`、`total`、`items`。片库默认只显示“大到值得缓存”的：**电影单文件 ≥ 40 GB、剧集单集 ≥ 10 GB**，并过滤预告/花絮；`total=0` 可能是因为片源里没有达到阈值的文件，先用 `GET /api/browse?path=<sourceMount>` 看原始目录结构再下结论。

3. **确认控制台状态正常**

```http
GET /api/state
```

核对 `disks[]` 的 `totalGB`/`freeGB` 都大于 0（为 0 说明取磁盘空间失败），`counts` 存在，`tasks` 为数组。

4. **运行自检**

```powershell
node scripts\doctor.mjs
```

（如改了端口，设 `REELCACHE_PORT=<端口>` 再跑。）  
要求 `SUMMARY` 里 `fail=0`；有 `FAIL` 先按提示修完再交付；`WARN` 视情况处理并向用户说明。`doctor` 在未启动控制台时会给出 Web 相关 `SKIP`，不算失败。

## 第 4 步：安装后台下载守护（可选，需用户明确同意）

先向用户说明：

- 不装：控制台可正常浏览/点“立即下载”；但排队任务不会自动持续下载，重启后也不会自动运行（需要时得手动启动 `engine\cache-daemon.ps1` 或重新点“立即下载”）。
- 装了：注册两个计划任务 —— `Reelcache-Daemon`（开机启动的常驻调度器，自动连续下载队列）和 `Reelcache-Sync`（单次下载兜底入口，控制台“立即下载”兜底用）。
- 需要**管理员权限**（会弹 UAC 确认），且要求 `cache-config.json`、`alist.credentials.json` 位于仓库根目录（默认行为；自定义 `REELCACHE_HOME` 时需用 `-ConfigFile` 指定并自行确认凭据位置）。

用户同意后，在管理员 PowerShell 中执行（或你以获授权的提权方式执行）：

```powershell
powershell -ExecutionPolicy Bypass -File scripts\install-windows.ps1
schtasks /run /tn Reelcache-Daemon
```

- 卸载：`powershell -ExecutionPolicy Bypass -File scripts\install-windows.ps1 -Uninstall`（只删这两个任务，不删任何数据）。
- 若用户拒绝管理员权限：跳过并明确告知影响即可，不要反复索要。

## 第 5 步：交付小结（给用户的最终回复）

简洁列出：

- 配置结果：控制台地址（`http://127.0.0.1:8088` 或局域网地址）、片源挂载、缓存目录、本地缓存挂载名；是否自动创建了 Local 挂载。
- 验证结果：索引视频数 / 片库作品数、磁盘可用空间、`doctor` 结果（pass/warn/fail）。
- 怎么用：打开控制台 → 片库里选片加集数 → “正在准备”看进度 → 绿色后可直接播放；电视/播放器通过 AList 的 WebDAV（`<alistBase>/dav/`）或 AList 页面访问 `cacheMount`。
- 配置文件位置与重新配置方式：再次打开 `http://127.0.0.1:8088/setup`（密码留空表示不修改已存凭据）。
- 后台守护是否已安装；若未安装，提醒手动“立即下载”/后续可再装。
- 提醒不要提交/外发 `alist.credentials.json`。**任何情况下都不在回复里写密码。**

## 常见排障（详细版见 references/alist-and-config.md）

| 现象 | 先做什么 |
|---|---|
| 片库一直为空 | 点/调 `POST /api/search/rebuild`，看 `/api/index/status` 的 `progress.error`；确认片源里确实有 ≥ 阈值（默认电影 40 GB / 单集 10 GB）的视频；看 `doctor` |
| AList 报 `need verify` | 夸克TV 未完成授权：在 AList 管理页该存储上刷新二维码 → 手机夸克 App 扫码并在手机上点确认 → 回到存储列表点 **禁用 → 启用**（等几秒，必要时再启用一次）。**不要在编辑页点“保存”**——空表单会覆盖 `query_token`/`device_id`，导致反复重新生成二维码 |
| AList 报 `设备数超限` | 手机夸克 App →「登录设备管理」解绑旧 TV 设备后重试 |
| 页面磁盘显示 0 GB | 确认为最新版代码；检查缓存目录是否可写；看 `doctor` 的“控制台磁盘统计”项 |
| 控制台端口 8088 被占 | 设 `REELCACHE_PORT` 换端口启动，后续请求与 `doctor` 都用新端口 |
| `doctor` 报 JSON 含 BOM | 用 `/api/setup/apply` 重新保存（自动写无 BOM），或按提示用 UTF-8 无 BOM 重写 |
| 本地缓存挂载名在电视上显示异常 | 把 `cacheMount` 改为 `/local-cache`（在 `/setup` 重配，或在 AList 改挂载名后重配），同时保持 AList 挂载一致 |
| 登录 AList 失败 | 确认 AList 已启动、地址/端口正确、账号是 AList **管理员** |

## 参考

- `skills/reelcache-setup/references/alist-and-config.md`：AList API 配方、配置字段与默认值、环境变量、QuarkTV 授权细节。
- 仓库文档：`README.md`、`docs/configuration.md`、`docs/troubleshooting.md`、`scripts/doctor.mjs`。
