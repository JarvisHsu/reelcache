# 排障笔记

这里记的都是**真实环境里遇到过并定位到根因**的问题。按症状查。

---

## 1. 速度只有 0.2 MB/s，但网盘明明不慢

**症状**：配置了 16 路并发，实际速度 0.1–0.3 MB/s；`Get-NetTCPConnection` 看进程只有 2 条连接。

**根因**：.NET Framework 的隐藏默认值

```
[System.Net.ServicePointManager]::DefaultConnectionLimit = 2
```

开了 16 个 worker，但真正能同时建立的 TCP 只有 2 条，其余全在排队。

**验证**：

```powershell
# 下载进程的连接数
$p = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
     Where-Object { $_.CommandLine -match 'cache-sync\.ps1' }
Get-NetTCPConnection -OwningProcess $p.ProcessId -State Established | Measure-Object
```

**修复**：引擎启动时调高（`cache-sync.ps1` 已内置）：

```powershell
[System.Net.ServicePointManager]::DefaultConnectionLimit = 32
```

修复后同一部片：**0.18 MB/s → 48 MB/s**。

---

## 2. 任务永远「排队中」，日志每 10 秒一条「编排: 选中 N 部」

**症状**：`cache.log` 里反复出现「编排: 选中 1 部并发」「sync 启动 pid=…」，但文件一个字节都不动。

**根因**（三个叠在一起）：

1. 该任务的 `size` 是 0（创建时没探测到大小）
2. 引擎遇到 `size=0` 会走 WebDAV `PROPFIND` 取大小
3. **这个目录在 WebDAV 里不存在 → 404**，而那段代码没有 `try/catch`
   → 异常把子进程直接打崩 → `catalog` 里状态永远停在 `pending`
   → 调度器下一轮再来一次，无限循环

**验证**：

```powershell
# 手动跑一次，看 stderr
powershell -NoProfile -File engine\cache-sync.ps1 `
  -TaskFile "D:\MediaCache\state\task-xxxx.arg" -RunSeconds 5
# 如果看到 Exception calling "GetResponse" ... (404)
```

```powershell
# 对照：同一个路径，API 能拿到大小吗？
# POST /api/fs/get  {"path":"/media/..."}  → code:200, size:76037125879
```

**修复**（引擎已内置）：

- WebDAV 取大小失败 → 回退 `POST /api/fs/get`
- 两条都失败 → 写 `lastError` + `nextAttemptAt`（退避 30 分钟），**不再崩进程**
- WebDAV 探测 404 → 自动改用 `raw_url` 直链下载

---

## 3. 点「缓存全部」没反应，任务加了又消失

**症状**：网页显示已加入片单，但几秒后任务没了；日志出现
「已取消的任务不再写回: /media/…」。

**根因**：该路径**以前被取消过**，`cancelled.json` 里有墓碑。
加入片单只写了 `watchlist.json`，没撤销墓碑 → 保存逻辑把任务又剔除了。

**验证**：

```powershell
Select-String -Path D:\MediaCache\state\cancelled.json -Pattern '片名关键字'
```

**修复**（服务端已内置）：`/api/watchlist/add` 会同步撤销这些路径的墓碑。

---

## 4. 播放报 `object not found`

**症状**：点集数格子，AList 播放页 404。

**根因**：缓存文件名带后缀（默认 `【本地】`），但拼 URL 用的是源路径（不带后缀）。

```
源:   /media/影视/Some.Movie.2026.mkv
缓存: /★本地缓存★/影视/Some.Movie.2026 【本地】.mkv   ← 正确
错拼: /★本地缓存★/影视/Some.Movie.2026.mkv          ← 404
```

**修复**：服务端 `playPath` 从 `localPath`（而不是 `vpath`）推导。
自己写脚本时记得同样处理。

---

## 5. 明明两部在下载，页面只显示一部

**症状**：进程里确实有 2 个 `cache-sync`，网页「正在准备」只有 1 张卡。

**根因**：

1. 其中一个任务的 `catalog.state` 还停在 `pending`（编排没来得及刷新），
   服务端按 `state === 'downloading'` 计数 → 少算一部
2. 页面过滤条件用了 `size > 0`，而那个任务 `size` 是 0 → 被隐藏

**修复**：

- 服务端按**实际已写字节**派生状态：`pending && have>0` → 视为 `downloading`
- 页面过滤改成「有实际进度」（`have>0` 或状态为 downloading/paused），不再看 `size`
- `size` 为 0 时从 AList API 补录，写进独立的 `sizes.json`（不抢写 `catalog.json`）

---

## 6. 排队面板打开是空的

**症状**：点「N 部排队中」，面板标题有数字，列表 0 行。

**根因**：筛选条件写成 `size === 0`（想表达"还没开始"）。后来补录了总大小，
所有排队任务都有 `size > 0` → 全被过滤掉。

**修复**：用 `state === 'pending'` 判断，不要用 `size`。

---

## 7. 下载到一半被"任务已被移除，中止本轮"

**症状**：日志里出现「任务已被移除，中止本轮」，随后又「片单加入」同一路径。

**根因**：某个工具/脚本**整体覆盖了 `catalog.json`**（例如把测试前的快照还原回去），
把下载器刚写的进度和状态一起回滚了。

**教训**：

- 任何工具都只应**增删自己那一条**，不要整份覆盖
- 需要改 `catalog.json` 时，先读最新版本再改（本项目的 `api-test.mjs` 曾经踩过这个坑）

---

## 8. PowerShell 脚本中文乱码 / 语法报错

**症状**：

```
表达式或语句中包含意外的标记"failed'
```

**根因**：`.ps1` 保存成 **UTF-8 无 BOM**，Windows PowerShell 5.1 会按 GBK 解析中文注释，
导致后面的引号错位。

**修复**：所有 `.ps1` 必须以 **UTF-8 with BOM** 保存。可用：

```powershell
[IO.File]::WriteAllText($p, (Get-Content $p -Raw -Encoding UTF8), (New-Object Text.UTF8Encoding($true)))
```

> 这条也适用于仓库里所有 `engine/*.ps1`。CI 里有一个检查会盯着。

---

## 9. 半成品文件巨大但进度很少

**症状**：`parts\xxx.part` 一上来就是 70 GB。

**说明**：这是**稀疏文件**（预分配长度，不占实际空间）。查真实占用：

```powershell
(Get-Item D:\MediaCache\parts\xxx.part).Length / 1GB     # 逻辑长度
fsutil file queryallocatedranges D:\MediaCache\parts\xxx.part  # 实际分配范围
```

如果磁盘不支持稀疏文件，引擎会打一条 WARN 并退化成普通写入（期间临时占用会偏大）。

---

## 10. 页面改了没生效 / 一直显示旧版本

- 页头有一个 `vHH:MM` 构建标记，先确认看到的是新构建
- Service Worker 会缓存壳；强制刷新：`Ctrl + Shift + R`
- 控制台有版本自愈：`/api/build` 变了会让打开的标签页自动重载

---

## 11. 拿不到 AList token

```
{"code":401,"message":"Guest user is disabled, login please"}
```

说明请求没带认证。要么带 `Authorization: <token>`，要么先 `POST /api/auth/login`。
Reelcache 的引擎和服务端都会自己登录拿 token。

---

## 12. 片库是空的 / 提示“索引里还没有影片”

**常见原因**：AList 片源挂载当时还没授权好（比如夸克TV 扫码未完成）时自动建索引，得到的是一份空索引；旧版会把它当成 6 小时内有效，于是一直空白。

处理：

1. 打开控制台 →「片库」页，点标题右侧的 **「重建索引」**（会显示“正在建索引：已扫 X 目录 / Y 部”，完成后自动刷新片库）。
2. 如果几秒后仍显示失败/为空，看提示或运行 `node scripts\doctor.mjs` 检查 AList 登录与 `/quark` 挂载。
3. 夸克TV 重新授权：在 AList 管理页只点该存储的 **禁用 → 启用**（两步初始化）；扫码确认后**不要在编辑页点保存**，否则会清掉 `query_token` 让二维码反复失效。
4. 片库只列 ≥40 GB 的电影与单集 ≥10 GB 的剧集，阈值可在设置里调；小文件不进片库是正常的。

新版在索引为空/构建失败时不会写入有效索引，会自动重试并给出错误；`GET /api/index/status` 可以查看索引状态。

## 13. 页面磁盘显示 0 GB / 下载被“磁盘空间不足 剩余 0 B”卡住

**原因**：控制台或引擎以服务账户（如 `LocalService`）运行时，对盘根目录没有访问权限，`statfs("E:\\")` 或 `Get-PSDrive` 取不到容量，被静默当成 0。

- 新版本已改为优先对真实可写目录（`contentDir` / `contentRoots[i].path`）取剩余空间，并在取不到时明确报错。
- 若仍出现：确认配置里的 `contentDir` 存在且服务账户有读写权限；运行 `node scripts\doctor.mjs` 看“磁盘空间”和“控制台磁盘统计”两项。
- 页面容量显示 0 时不要直接点下载，先修权限/升级版本。

---

## 收集诊断信息

提 issue 时请附上：

```powershell
node --version
(Get-Content cache-config.json -Raw) -replace '"(Password)"\s*:\s*"[^"]*"', '"$1":"***"'
Get-Content D:\MediaCache\state\cache.log -Tail 50
```

**永远不要**附上 `alist.credentials.json` 的原文。
