# 配置说明

所有配置集中在仓库根目录的 `cache-config.json`（路径可用 `REELCACHE_CONFIG` 覆盖）。
凭据在 `alist.credentials.json`。

> 两份文件都已列入 `.gitignore`，**不要提交到公开仓库**。

## 路径

| 字段 | 默认 | 必填 | 说明 |
|---|---|---|---|
| `cacheRoot` | `D:\MediaCache` | ✅ | 缓存总目录（状态、半成品、成品都在这下面） |
| `contentDir` | `<cacheRoot>\content` | ✅ | 实际放视频的目录，需要挂载进 AList |
| `stateDir` | `<cacheRoot>\state` | ✅ | `catalog.json` / 进度文件 / 日志 / 锁 |
| `contentRoots` | 单盘 | | 多盘配置，见下 |

## AList

| 字段 | 默认 | 说明 |
|---|---|---|
| `alistBase` | `http://127.0.0.1:5244` | AList 地址（**服务端视角**，不是电视看到的地址） |
| `alistLog` | 空 | AList 日志文件；用于「有人播放时让路」。留空则关闭该特性 |
| `sourceMount` | `/media` | 网盘挂载点，任务路径前缀 |
| `cacheMount` | `/★本地缓存★` | 本地缓存挂载点，拼播放地址用 |

## 下载引擎

| 字段 | 默认 | 说明 |
|---|---|---|
| `maxConcurrentTasks` | `2` | 同时下载几部作品 |
| `maxConcurrentDownloads` | `16` | 每部几路 Range 并发。**16 是实测甜点**；机械硬盘建议 4–6 |
| `chunkMB` | `16` | 单次 Range 请求大小 |
| `runSecondsPerCycle` | `86400` | 单个下载进程最长运行时间（秒） |
| `minSpeedMbps` | `10` | 一轮均速低于此值 → 中止并退避 |
| `backoffMinutes` | `30` | 失败后的退避时间 |
| `maxTotalMbps` | `0` | 总限速；`0` = 不限 |
| `autoQueueOnPlay` | `false` | 检测到播放时是否自动入队 |
| `localNameSuffix` | `【本地】` | 缓存副本的文件名后缀 |
| `videoExtensions` | `.mkv .mp4 .ts .m2ts .avi .mov .wmv .flv .rmvb .iso .mpg .mpeg` | 识别为视频的扩展名（小写、带点）。**缺省或为空时自动使用这组默认值**——旧版本升级上来的配置没有这个键也能正常入队、显示任务、清理，不会把所有文件当成「不是视频」 |
| `watchlistPriority` | `10` | 片单 / 追剧任务入队时的优先级（数字越大越先下，与页面 high=20 / normal=10 / low=0 同一套刻度）。缺省按 `10` 处理 |

> **连接数提醒**：`maxConcurrentDownloads` 会被 `.NET DefaultConnectionLimit` 卡住，
> 引擎已自动调高；如果你自己改写过引擎，记得同步改这一行，否则会莫名其妙只有 0.2 MB/s。

## 容量与回收

| 字段 | 默认 | 说明 |
|---|---|---|
| `maxCacheGB` | `400` | 缓存总量上限 |
| `retentionDays` | `7` | 保留天数（按「最近播放时间」倒推） |
| `minFreeGB` | `5` | 下载前要求磁盘至少剩余多少 |
| `seriesAhead` | `3` | 剧集缓存时，是否预取后续集数 |
| `cleanupDeletedSource` | `false` | 清理时检查网盘源是否还在：确认源已删除（列目录成功但文件已不在，或目录已不存在）的本地缓存直接清理，不等 `retentionDays` 天。只认 AList 的明确答复，查询失败/超时一律跳过不删。缺省 `false` = 不检查源 |

## 多盘

```jsonc
"contentRoots": [
  { "path": "D:\\MediaCache\\content",       "drive": "D", "label": "D盘", "partsDir": "D:\\MediaCache\\parts"   },
  { "path": "D:\\MediaCache\\content\\E盘",  "drive": "E", "label": "E盘", "partsDir": "D:\\MediaCache\\parts-E" }
]
```

- `path`：该盘在 `contentDir` 下的子目录（通常用 junction 指到另一块盘）
- `drive` / `label`：网页展示用
- `partsDir`：该盘的半成品目录，**必须和 `path` 同卷**
- 新任务落到哪块盘：按剩余空间比例

## 环境变量

| 变量 | 默认 | 作用 |
|---|---|---|
| `REELCACHE_PORT` | `8088` | 控制台端口 |
| `REELCACHE_HOST` | `0.0.0.0` | 监听地址 |
| `REELCACHE_HOME` | 仓库根 | 配置与凭据所在目录 |
| `REELCACHE_CONFIG` | `<home>/cache-config.json` | 配置文件 |
| `REELCACHE_CREDENTIALS` | `<home>/alist.credentials.json` | 凭据文件 |
| `REELCACHE_SYNC_TASK` | `Reelcache-Sync` | 调度器触发的计划任务名（仅用于覆盖，默认与 `install-windows.ps1` 创建的任务名一致） |
| `DEEPSEEK_API_KEY` | 空 | 可选：片名中文翻译 |
| `DEEPSEEK_BASE_URL` | `https://api.deepseek.com` | 可选 |
| `DEEPSEEK_MODEL` | `deepseek-chat` | 可选 |

## 片名翻译（可选）

网页里的中文名来自两层：

1. `state/titles.json` —— 本地词表，命中优先（也可以手工改）
2. DeepSeek 自动翻译 —— 只翻译「纯英文且未收录」的名字，结果会持久化

不配 Key 也能用：只是英文片名保持原文。

```powershell
$env:DEEPSEEK_API_KEY = "sk-..."
node web\server.mjs
```
