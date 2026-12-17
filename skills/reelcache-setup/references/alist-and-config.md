# 参考：AList 接口、配置字段与排障

本文件配合 `skills/reelcache-setup/SKILL.md` 使用，供 AI 助手在排障或手工补步骤时查阅。

## 1. 目录与运行结构（默认布局）

```
<仓库根 / REELCACHE_HOME>/
├─ cache-config.json          # 主配置（UTF-8 无 BOM，.gitignore 忽略）
├─ alist.credentials.json     # AList 凭据（UTF-8 无 BOM，.gitignore 忽略）
├─ web\server.mjs             # 控制台服务（零依赖 Node ≥18，默认 0.0.0.0:8088）
├─ web\index.html             # 控制台页面
├─ web\setup.html             # 白屏安装向导页面（/setup）
├─ engine\                    # PowerShell 下载引擎
│  ├─ cache-daemon.ps1        # 常驻调度器：循环调用编排器
│  ├─ cache-cycle.ps1         # 单轮编排：选任务、起 sync 子进程
│  ├─ cache-sync.ps1          # 单个文件的分块下载进程
│  ├─ cache-cleanup.ps1       # 缓存回收
│  └─ cache-lib.ps1           # 公共函数
├─ scripts\
│  ├─ start-console.cmd       # 双击启动控制台
│  ├─ setup-windows.cmd/.ps1  # 命令行安装向导（支持非交互参数）
│  ├─ install-windows.ps1     # 注册/卸载计划任务 Reelcache-Daemon / Reelcache-Sync
│  └─ doctor.mjs / doctor.cmd # 部署自检
└─ skills\reelcache-setup\    # 本 AI 向导 skill
```

缓存目录默认 `D:\MediaCache`（可改）：

```
<缓存目录>/
├─ content\   # 实际视频文件（AList 的 Local 挂载根目录指向这里）
├─ state\     # catalog.json / watchlist.json / search-index.json / cache.log / dl\*.done 等
└─ parts\     # 分块下载中的半成品
```

## 2. 控制台 HTTP 接口速查

| 方法 | 路径 | 用途 |
|---|---|---|
| GET | `/api/build` | 轻量存活探测（返回 `{"ok":true}` 等） |
| GET | `/api/state` | 总览：`tasks`、`disks[]`（`totalGB/freeGB`）、`counts` 等 |
| GET | `/api/setup/status` | 向导状态：`configured/missing/errors/values/alistUser` |
| POST | `/api/setup/test-alist` | 登录 AList、列出存储、可选验证片源挂载 |
| POST | `/api/setup/apply` | 校验并写出配置，当前进程立即生效 |
| POST | `/api/search/rebuild` | 重建影片索引（后台执行） |
| GET | `/api/index/status` | 索引状态：`indexing/progress{dirs,found,error}/videos/entries/builtAt` |
| GET | `/api/library?limit=5` | 片库（按作品聚合）：`total/items/indexing/progress/builtAt` |
| GET | `/api/browse?path=<vpath>` | 直接浏览片源目录（仅限 `sourceMount` 之下） |
| GET | `/api/search?q=<关键词>` | 搜索索引条目 |
| POST | `/api/watchlist/add` | 加片单，body `{"paths":["/quark/..."]}` |
| POST | `/api/task/now` | 立即下载，body `{"path":"/quark/..."}`（直接 spawn `cache-sync.ps1`） |
| POST | `/api/run` | 触发一轮下载（写 `run-now.flag` 并 `schtasks /run Reelcache-Sync`） |

`schema` 里 `sourceMount`、`cacheMount` 路径都以 `/` 开头；`cacheRoot` 不能是磁盘根目录（如 `D:\`）。

## 3. AList 侧接口配方（`/api/setup/*` 内部使用）

以下操作用于排障或手工补做；正常流程直接调控制台的 `/api/setup/*` 即可。

### 3.1 登录与列存储

```http
POST <alistBase>/api/auth/login
Content-Type: application/json

{"username":"admin","password":"<密码>"}
```

返回 `data.token`，后续管理接口带 `Authorization: <token>`。

```http
POST <alistBase>/api/admin/storage/list
Authorization: <token>
```

返回 `data.content[]`，每项含 `id / mount_path / driver / status / disabled / addition`。
`status` 首行可能是 `work`（正常）或 `need verify: <body><img src="data:image/...">` 等异常。

### 3.2 检查挂载能否列出文件

```http
POST <alistBase>/api/fs/list
Authorization: <token>
Content-Type: application/json

{"path":"/quark","password":"","page":1,"per_page":20}
```

`code===200` 且 `data.content` 为数组即正常；`message` 常见错误：

- `need verify` / `verify`：片源（尤其夸克TV）未完成授权，见 §5。
- `设备数超限`：网盘侧设备配额满，见 §5。

### 3.3 创建 Local 本地缓存挂载（missing 时）

仅当 AList 里没有同名挂载、或用户同意新建时：

```http
POST <alistBase>/api/admin/storage/create
Authorization: <token>
Content-Type: application/json; charset=utf-8

{
  "mount_path": "/★本地缓存★",
  "order": 0,
  "remark": "Reelcache local cache (auto setup)",
  "cache_expiration": 30,
  "web_proxy": false,
  "webdav_policy": "native_proxy",
  "down_proxy_url": "",
  "down_proxy_sign": true,
  "extract_folder": "front",
  "enable_sign": false,
  "driver": "Local",
  "order_by": "name",
  "order_direction": "asc",
  "addition": "{\"root_folder_path\":\"D:\\\\MediaCache\\\\content\",\"thumbnail\":false,\"use_ffmpeg\":false,\"thumb_cache_folder\":\"\",\"thumb_concurrency\":\"16\",\"thumb_pixel\":\"320\",\"video_thumb_pos\":\"20%\",\"show_hidden\":false,\"mkdir_perm\":\"755\"}",
  "status": "work"
}
```

> 注意：`addition` 是 **JSON 字符串**，不是嵌套对象；`root_folder_path` 必须等于 `<cacheRoot>\content`。  
> 已存在同名挂载但不是 `Local` 驱动、或根目录不一致时，不要强行覆盖：让用户换挂载名（如 `/local-cache`）或先在 AList 改好。

## 4. 配置字段速查（`cache-config.json`）

完整字段见 `docs/configuration.md`；常用项：

| 字段 | 默认/示例 | 说明 |
|---|---|---|
| `cacheRoot` | `D:\MediaCache` | 缓存总目录 |
| `contentDir` | `<cacheRoot>\content` | 视频成品目录；AList 的 Local 挂载指向它 |
| `stateDir` | `<cacheRoot>\state` | 状态/日志/进度 |
| `contentRoots` | 单盘 | 多盘配置数组；向导会按 `contentDir` 生成单盘项（含 `drive`、`partsDir`） |
| `alistBase` | `http://127.0.0.1:5244` | AList 地址（本机/服务端视角，不是电视视角） |
| `sourceMount` | `/quark` | 片源挂载路径 |
| `cacheMount` | `/★本地缓存★` | 本地缓存挂载路径（拼播放地址） |
| `alistLog` | 空 | AList 日志文件，用于播放让路；可留空 |
| `maxConcurrentTasks` | `2` | 同时下载几部作品 |
| `maxConcurrentDownloads` | `16` | 每部 Range 并发数（机械盘建议 4–6） |
| `maxCacheGB` | `400` | 缓存总量上限 |
| `retentionDays` | `7` | 保留天数（按最近播放时间） |
| `autoQueueOnPlay` | `false` | 检测到播放时是否自动入队 |

`alist.credentials.json` 字段：`BaseUrl`、`Username`、`Password`（首字母大写）。两个文件都必须 **UTF-8 无 BOM**。

控制台环境变量：`REELCACHE_PORT`（默认 8088）、`REELCACHE_HOST`（默认 0.0.0.0）、`REELCACHE_HOME`（默认仓库根）、`REELCACHE_CONFIG`（默认 `<home>/cache-config.json`）、`REELCACHE_CREDENTIALS`（默认 `<home>/alist.credentials.json`）。

## 5. 夸克TV（QuarkTV）授权与常见错误

QuarkTV 是**两步初始化**：

1. AList 里启用该存储时会生成二维码并把 `query_token`、`device_id` 写进存储的 `addition`；状态显示 `need verify: ...二维码...`。
2. 手机夸克 App 扫码并点“确认授权”后，必须让驱动**再次初始化**，用 `query_token` 换取 `refresh_token`。在 AList 管理页存储列表操作：**先点“禁用”，再点“启用”**（等待几秒；若状态仍显示未授权/未确认，再禁用→启用一次）。

关键禁忌：

- **不要在 AList 的存储编辑页点“保存”**：表单里 `query_token` / `device_id` 常为空白旧值，一点保存就会覆盖掉，导致已扫的码作废、页面又生成新二维码，看似“扫码成功但不跳转”。
- 重新授权时只操作“禁用→启用”，不要改其他字段。
- `设备数超限`：到手机夸克 App →「登录设备管理」解绑旧 TV 设备后重试。
- 根目录看不到片库：把该存储的“根文件夹 ID / root_folder_id”改成夸克地址栏里的目标目录 ID 后禁用→启用。

AList 管理页：`<alistBase>/@manage`。

## 6. 本地缓存挂载验证（交付前可做）

拿到 `cacheMount` 后确认 WebDAV 可见：

- AList WebDAV 入口：`<alistBase>/dav/`
- 用户名/密码：AList 管理员账号（或该存储允许的账号）
- 路径：`<alistBase>/dav/<cacheMount 去掉开头的 />/`

如果电视端对 `/★本地缓存★` 显示/访问异常，改为 `/local-cache`：在 AList 改挂载名后，打开 `/setup` 或重新 `POST /api/setup/apply` 把 `cacheMount` 更新为 `/local-cache`。

## 7. 命令行工具（备用/自动化）

- 命令行向导：`powershell -ExecutionPolicy Bypass -File scripts\setup-windows.ps1 -NonInteractive -HomeDir <仓库> -AlistBase http://127.0.0.1:5244 -AlistUser admin -AlistPassword <密码> -SourceMount /quark -CacheRoot D:\MediaCache -CreateCacheMount -SkipInstall`
  （交互式可双击 `scripts\setup-windows.cmd`；密码不要留在命令行历史/日志里，非交互优先用环境变量或让用户网页填。）
- 自检：`node scripts\doctor.mjs`（退出码 0 = 无 FAIL；`WARN` 可接受但需说明）。
- 计划任务：`scripts\install-windows.ps1`（管理员；注册 `Reelcache-Daemon` 开机 + `Reelcache-Sync` 单次兜底；`-Uninstall` 仅删任务）；装完执行 `schtasks /run /tn Reelcache-Daemon` 立即启动，或等重启。
- 卸载/回退：默认只移除计划任务，**保留**缓存、配置和状态；不要擅自删除 `content/`、`state/` 等用户数据。

## 8. 排障补充

- **片库为空**：`GET /api/browse?path=<sourceMount>` 看目录结构；确认有视频文件；默认入库阈值电影 ≥ 40 GB、剧集单集 ≥ 10 GB（`docs/configuration.md` 可调）；`GET /api/index/status` 看扫描目录数与错误；必要时重调 `POST /api/search/rebuild`。
- **索引很久不结束**：`progress.dirs/found` 是否在涨；索引内部上限 10 分钟 / 50000 条；大网盘可等它建完再刷新。
- **磁盘统计为 0**：`/api/state` 的 `disks` 依赖对 `contentDir` 调 `statfs`；检查缓存目录存在且进程有权限；老版本代码请升级。
- **下载不动**：先看 `<stateDir>\cache.log` 最后几行与 `/api/state` 的 `tasks`（`state`、`nextAttemptAt`、`lastError`）；确认后台守护在跑（装没装计划任务、`schtasks /query /tn Reelcache-Daemon`）；空间不足/退避/暂停都会写明原因。
- **控制台重启**：关闭 `start-console.cmd` 窗口或结束后台 `node web\server.mjs` 进程即可；下载子进程独立运行，会被守护拉起或下次继续（断点续传）。
- **编码问题**：配置 JSON 含 BOM 会被 `doctor` 判 FAIL，用 `/api/setup/apply` 重写即可；仓库 `.ps1` 必须保留 BOM（`efbbbf`）。
