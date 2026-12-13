# 接入 AList

Reelcache 不直接对接网盘，而是把 **AList** 当作唯一的上游。好处是：

- 换网盘只要改 AList，不用改 Reelcache
- AList 已经处理了各家网盘的登录、限速、直链签名
- WebDAV / REST API 都是 AList 稳定提供的接口

## 1. 前置：AList 侧需要什么

| 项 | 说明 |
|---|---|
| AList 版本 | v3.3x 以上（用到 `/api/fs/get`、WebDAV、`/api/auth/login`） |
| 管理员账号 | 下载引擎要用它登录；**游客账号不够**（`Guest user is disabled`） |
| 至少一个存储挂载 | 例如把夸克挂到 `/media` |
| 本地缓存目录也挂载进来 | 例如把 `D:\MediaCache\content` 挂成 `/★本地缓存★`，电视端才能播放副本 |
| AList 日志路径 | 配到 `alistLog`；用于「有人正在播放时让路」，可留空关闭 |

验证 AList 可用：

```powershell
# /ping 应该返回 pong
curl.exe http://127.0.0.1:5244/ping
```

## 2. 三条通道及降级顺序

下载引擎对每个文件按下面的顺序尝试：

```
① WebDAV PROPFIND 取大小 ──失败──▶ ② AList API /api/fs/get 取大小
                                            │
③ WebDAV Range 探测 (0-0) ──失败──▶ ④ 改用 /api/fs/get 返回的 raw_url 直链
```

### ① WebDAV（首选）

```
PROPFIND  http://<alist>/dav/<sourceMount>/<相对路径>
Authorization: Basic base64(user:pass)
Depth: 0
```

- 优点：AList 会做统一限速/缓存，通常最快
- 缺点：**不是所有目录都可见**。实测某些目录名（例如以 `...` 结尾）会让 WebDAV 返回 404，
  而 REST API 完全正常

### ② AList REST API

```http
POST /api/auth/login
{"username":"admin","password":"***"}
→ {"code":200,"data":{"token":"..."}}

POST /api/fs/get
Authorization: <token>
{"path":"/media/xxx.mkv","password":""}
→ {"code":200,"data":{"size":76037125879,"raw_url":"https://...","sign":"..."}}
```

用途：取真实大小（`size`）、取直链（`raw_url`）、列目录（`/api/fs/list`）。

### ③ 签名直链（raw_url）

`/api/fs/get` 返回的 CDN 直链，**不需要任何认证头**，原生支持 `Range`：

```
GET <raw_url>
Range: bytes=0-16777215
→ 206 Partial Content
```

注意点：

- 是**签名 URL**，会过期；只在当轮使用，不落盘
- 走这条通道时不要带 `Authorization`（部分实现会 401）
- 单连接速度通常 2–16 MB/s，靠多路并发叠加（实测 16 路合计 ~48 MB/s）

## 3. 关于 `sourceMount` / `cacheMount`

```jsonc
{
  "sourceMount": "/media",        // 网盘在 AList 的挂载点
  "cacheMount":  "/★本地缓存★"     // 本地缓存目录在 AList 的挂载点
}
```

- `sourceMount` 是**任务路径的根**：所有 `vpath` 都必须以它开头，否则网页拒绝
- `cacheMount` 只用于拼「播放地址」：把本地文件映射回 AList 的可访问路径

### 名字后缀的坑

为了避免"源文件"和"本地副本"在 AList 里同名冲突，缓存文件名会加后缀：

```
源:   /media/影视/Some.Movie.2026.mkv
缓存: D:\MediaCache\content\影视\Some.Movie.2026 【本地】.mkv
播放: http://<alist>/★本地缓存★/影视/Some.Movie.2026 【本地】.mkv
```

> 如果你按 `vpath`（不带后缀）去拼播放地址，AList 会回 `object not found`。
> Reelcache 服务端已经按 `localPath` 推导 `playPath`，自己写脚本时要注意这点。

## 4. 目录映射

`contentRoots` 决定缓存落在哪块盘；可以配多块盘：

```jsonc
"contentRoots": [
  { "path": "D:\\MediaCache\\content",        "drive": "D", "label": "D盘", "partsDir": "D:\\MediaCache\\parts"   },
  { "path": "D:\\MediaCache\\content\\E盘",   "drive": "E", "label": "E盘", "partsDir": "D:\\MediaCache\\parts-E" }
]
```

- 语义是：`E盘` 是 `D:\MediaCache\content` 下的一个子目录（通常用 junction 指到真别的盘）
- 选择哪个盘由服务端的剩余空间比例决定
- 半成品（`partsDir`）必须和最终文件在**同一个卷**，否则完成时要跨盘整文件复制（几十 GB 会非常慢）

## 5. 自检清单

上线前按顺序跑一遍：

```powershell
# 1. AList 活着
curl.exe -s http://127.0.0.1:5244/ping

# 2. 能登录（把密码换成你的）
curl.exe -s -X POST http://127.0.0.1:5244/api/auth/login `
  -H "Content-Type: application/json" `
  -d '{\"username\":\"admin\",\"password\":\"***\"}'

# 3. 能列目录（token 换成上一步的）
curl.exe -s -X POST http://127.0.0.1:5244/api/fs/list `
  -H "Authorization: <token>" -H "Content-Type: application/json" `
  -d '{\"path\":\"/media\",\"password\":\"\",\"page\":1,\"per_page\":10}'

# 4. 能取大小 + 直链
curl.exe -s -X POST http://127.0.0.1:5244/api/fs/get `
  -H "Authorization: <token>" -H "Content-Type: application/json" `
  -d '{\"path\":\"/media/影视/xxx.mkv\",\"password\":\"\"}'

# 5. 启动控制台，看 /api/state 是否 200
node web\server.mjs
curl.exe -s http://127.0.0.1:8088/api/state | more
```

## 6. 安全提醒

- AList 管理员密码以**明文**存在 `alist.credentials.json`，该文件已在 `.gitignore` 中
- 控制台本身没有登录态：请只在内网使用，或前面加一层反向代理（Nginx basic auth / Authelia）
- 不要把 `alist.credentials.json`、`cache-config.json` 提交到公开仓库
