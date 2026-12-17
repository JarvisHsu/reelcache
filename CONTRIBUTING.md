# 贡献指南

感谢你愿意花时间。这个项目起源于"自己家里用着难受"，所以**真实使用场景里踩到的坑**比抽象功能更受欢迎。

## 提 Issue 之前

1. 先翻 [docs/troubleshooting.md](docs/troubleshooting.md)，大部分"慢/卡/不下载"都在里面
2. 搜一下现有 issue
3. 准备好诊断信息（见下）

## 报 Bug 请带上

```powershell
node --version
# 配置（请去掉密码！）
(Get-Content cache-config.json -Raw) -replace '"(Password)"\s*:\s*"[^"]*"', '"$1":"***"'
# 最近日志
Get-Content <stateDir>\cache.log -Tail 50
```

**绝对不要**粘贴 `alist.credentials.json` 的内容。

## 提 PR

```powershell
git clone https://github.com/JarvisHsu/reelcache.git
cd reelcache
git checkout -b fix/your-topic
```

提交前跑一遍自检：

```powershell
node web\smoke-test.mjs        # 前端静态 + 运行时检查
node web\api-test.mjs          # 接口回归（需要控制台已启动）
```

### 代码约定

- **零依赖**：`web/` 下不引入 npm 包；一个 `server.mjs` + 一个 `index.html` 是刻意为之
- **`.ps1` 必须 UTF-8 with BOM**：Windows PowerShell 5.1 否则会按 GBK 解析中文
- **不要整体覆盖 `catalog.json`**：只增删自己那条，否则会回滚下载器写入的进度
- 前端用 `el()` 构造 DOM，不拼 HTML 字符串
- 中文注释可以，但变量名/函数名用英文

### 提交信息

```
fix: <what> —— <why>
feat: <what>
docs: <what>
```

### 发布 Release 检查清单

发布前先把说明写进 `docs/releases/v<版本>.md`（纯 Markdown），再把它作为 Release 正文发布：

- 用 `[System.IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)` 或 `Get-Content -Raw -Encoding UTF8` 读取**纯文本**，不要把 `Get-Item`/`Get-Content` 的对象直接塞进 API body 或 `ConvertTo-Json`。
- 发布后核对三件事：正文首行正常、正文长度合理（不是几万字符的对象转储）、不包含 `=>` / `PSPath` / `PSProvider` 等 PowerShell 对象痕迹。
- 用 GitHub API 更新已有 Release 正文可 `PATCH /repos/<owner>/<repo>/releases/<release_id>`（只传需要改的字段）。

## 可以认领的方向

见 [docs/roadmap.md](docs/roadmap.md)。特别欢迎：

- Linux/macOS 引擎（Python 版，复用同一份状态协议）
- Docker
- 不同网盘（115 / 阿里云盘 / OneDrive）在 AList 下的实测兼容性
