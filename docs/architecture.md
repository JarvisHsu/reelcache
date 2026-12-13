# 架构

Reelcache 由两个进程族组成：**控制台**（Node，长驻）与**下载引擎**（PowerShell，短命 + 调度器）。

```
                 ┌──────────────────────────────┐
  浏览器 / 电视 ─▶│  web/server.mjs  (HTTP :8088) │
                 │  · 聚合 state / library       │
                 │  · 片单、任务动作、立即下载     │
                 └───────┬──────────────┬────────┘
                         │ 读             │ 写
                 ┌───────▼──────┐  ┌────▼─────────┐
                 │ catalog.json │  │ watchlist    │
                 │ (任务真相源)  │  │ cancelled    │
                 └───────┬──────┘  └──────────────┘
                         │ 读写
        ┌────────────────▼─────────────────┐
        │ engine/cache-daemon.ps1（常驻）    │
        │ 每 ~10s：cache-cycle 选任务         │
        └────────────────┬─────────────────┘
                         │ 拉起（不等待）
        ┌────────────────▼─────────────────┐
        │ engine/cache-sync.ps1 -TaskFile   │
        │  · 取大小 / 建稀疏文件 / 分块下载   │
        │  · 每块进度文件 → 断点续传         │
        │  · 完成后原子改名 + 写 catalog     │
        └──────────────────────────────────┘
```

## 为什么是「短命子进程 + 调度器」

单进程长跑下载器的问题：崩溃即全丢、升级要停机、无法按需抢占。

Reelcache 换成：**每个下载进程只负责一部片子的一轮**。

- 进程死了 = 只丢当前这几十秒，进度都在块文件里
- 升级脚本 = 直接替换文件，下一轮自动用新逻辑
- 暂停/取消 = 网页改 catalog，下载进程在 2 秒内自己看到并退出
- 并发控制 = 调度器只拉起不超过 `maxConcurrentTasks` 个子进程

## 状态机

单个任务在 `catalog.json` 里的 `state`：

```
        ┌─────────┐  调度器选中   ┌─────────────┐  块全部完成   ┌──────┐
        │ pending │──────────────▶│ downloading │──────────────▶│ done │
        └────┬────┘               └──────┬──────┘               └──────┘
             │ 取大小失败/速度过低          │ 用户暂停
             ▼                            ▼
        ┌────────┐                   ┌────────┐
        │ failed │◀──────────────────│ paused │
        └────────┘   退避到期/重试     └────────┘
```

网页展示时**不直接信 `state`**，而是派生：

```
effState = exists ? 'done'
         : (state === 'pending' && have > 0) ? 'downloading'
         : state
```

原因：编排进程可能来不及把 `pending` 改成 `downloading`，只信磁盘状态会出现
「明明在写盘却显示排队」。

## 分块协议

1. `totalSize` 由 WebDAV `PROPFIND` 或 AList `/api/fs/get` 取得。
2. 把文件切成 `maxConcurrentDownloads` 个连续块（`segSize = ceil(total/conns)`）。
3. 用稀疏文件把 `.part` 预分配到 `totalSize`：
   - 先 `Enable-SparseFile`，再 `SetLength(total)`；
   - 否则某块从 28 GB 偏移开写时，文件会被真实撑到 28 GB。
4. 每个 worker 独占一个块，顺序读、按 `chunkMB` 一个 Range 请求；
   写到 `.part` 的对应偏移，并把自己块已写字节写进 `<hash>.b<N>.done`。
5. 全部块 `sum(.done) >= totalSize` → 原子改名到最终路径 → 写 `catalog`。

续传即：启动时读每个 `.b<N>.done`，从该块偏移继续。

### 连接数陷阱

.NET Framework 的 `ServicePointManager.DefaultConnectionLimit` 默认是 **2**。
即使开了 16 个 worker，实际只有 2 条 TCP 在传（实测 0.2 MB/s）。
`cache-sync.ps1` 启动时会把它调到 `maxConcurrentDownloads × 2`。

## 锁模型

| 锁 | 粒度 | 实现 |
|---|---|---|
| `cache.lock` | 全量扫描（`-OnlyQueue` 之外的兜底） | `FileStream(FileShare.None)` |
| `lock-task-<hash>.lck` | 单个任务 | 同上，按 vpath 的 MD5 前 12 位 |
| `lock-daemon.lck` | 调度器单实例 | 同上 |

进程退出时句柄自动释放，**不会出现僵尸锁**；若拿不到锁，说明确实有另一个进程在跑。

## 墓碑（cancelled.json）

取消 = 从 `catalog` 删除 + 在 `cancelled.json` 记一条。

- 调度器/保存逻辑看到墓碑路径 → 不再写回（防止"取消了我又给你加回来"）
- 用户**主动加入片单** → 撤销该路径的墓碑（明确意图优先）
- `sizes.json` 是独立的体积缓存，避免和下载器抢写 `catalog.json`

## 前端

单文件 `index.html`，无框架：

- `LIB` 来自 `/api/library`（由索引 + 中文名表合并而成）
- 作品层：目录 → 作品（季/集聚合）
- 准入过滤：电影 ≥ 40 GB / 单集 ≥ 10 GB（可配）
- 卡片状态由 `state + have + waitReason` 派生

## 安全边界

- 控制台默认监听 `0.0.0.0`，**没有内建鉴权** —— 请只在可信局域网暴露，或放到反向代理后面加认证。
- 凭据文件 `alist.credentials.json` 只含 AList 管理员账号，用于服务端调 AList API / WebDAV。
- 所有路径操作都有「必须在 `sourceMount` 之下」的检查，避免路径穿越。
