# AGENTS.md · Reelcache（影仓）

给 AI 编程/运维助手的仓库指南。

Reelcache 是给 [AList](https://github.com/AlistGo/alist) 用的 Windows 影视缓存器：零依赖 Node Web 控制台（`web/server.mjs` + `web/index.html`）+ PowerShell 5.1 下载引擎（`engine/`）。网盘是仓库，本地是缓存：把 AList 里的大文件按需分块下载到本地磁盘，再通过 AList 的本地存储挂载给电视/播放器。

## 用户让你安装 / 初始化 / 配置 / 排障 Reelcache 时

**先完整阅读并遵循 [`skills/reelcache-setup/SKILL.md`](skills/reelcache-setup/SKILL.md)**；接口配方、配置字段与排障细节见 [`skills/reelcache-setup/references/alist-and-config.md`](skills/reelcache-setup/references/alist-and-config.md)。

必须遵守的底线：

- 不要让用户手工编辑 JSON —— 优先用控制台 `/setup` 白屏向导，或 AI 直接调用 `/api/setup/*` 接口完成配置。
- **绝不输出、回显、提交密码**，也不要把 `alist.credentials.json` / `cache-config.json` 的内容贴到回复里。
- 不删除用户文件、不做递归删除；不改 IP / 网卡 / 防火墙 / 系统服务；涉及管理员权限的操作（如安装计划任务）必须先征得用户同意。
- 配置 JSON 必须是 **UTF-8 无 BOM**；仓库里的 `.ps1` 必须是 **UTF-8 with BOM**（PowerShell 5.1 否则按 GBK 解析）。
- 只做用户要求且环境允许的事；拿不准就先问，别猜。

## 修改仓库代码时

- **零运行时依赖**：不要引入 npm 包。
- 修改后自检：
  - `node --check web/server.mjs`（以及所有改动的 `.mjs`）
  - `node web/smoke-test.mjs`（需要控制台在跑，默认 `http://127.0.0.1:8088`，可用 `CACHE_API` 指定）
  - 需要时 `node web/api-test.mjs`（同样需要控制台在跑，且仓库根存在可用的 `cache-config.json`）
  - `.ps1` 用 PowerShell AST 做语法检查，并确认编码仍是 UTF-8 with BOM
- 新配置项要同步 `examples/cache-config.example.json` 与 `docs/configuration.md`。
- 不提交运行期/私密文件：`cache-config.json`、`alist.credentials.json`、`content/`、`state/`、`parts/`、`*.log` 等（见 `.gitignore`）。
- 用户可见行为变化要更新 `README.md` 与 `docs/troubleshooting.md`。
