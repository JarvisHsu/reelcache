# Reelcache 安装脚本（Windows）
# 作用：注册两个计划任务
#   Reelcache-Daemon  常驻调度器，开机自启，失败自动重启
#   Reelcache-Sync    单次下载（守护进程没跑时的兜底入口）
#
# 用法（管理员 PowerShell）：
#   powershell -ExecutionPolicy Bypass -File scripts\install-windows.ps1
#   powershell -ExecutionPolicy Bypass -File scripts\install-windows.ps1 -Uninstall

[CmdletBinding()]
param(
    [string]$ConfigFile = '',
    [switch]$Uninstall
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$engine = Join-Path $repo 'engine'
$daemon = Join-Path $engine 'cache-daemon.ps1'
$cycle = Join-Path $engine 'cache-cycle.ps1'

if (-not $ConfigFile) { $ConfigFile = Join-Path $repo 'cache-config.json' }

if ($Uninstall) {
    foreach ($n in @('Reelcache-Daemon', 'Reelcache-Sync')) {
        $out = schtasks /query /tn $n 2>&1
        if ($LASTEXITCODE -eq 0) {
            schtasks /delete /tn $n /f | Out-Null
            Write-Host "  已删除计划任务: $n" -ForegroundColor Yellow
        }
    }
    return
}

# ---- 前置检查
if (-not (Test-Path -LiteralPath $ConfigFile)) {
    throw "找不到配置文件: $ConfigFile（先 copy examples\cache-config.example.json cache-config.json 再改）"
}
if (-not (Test-Path -LiteralPath (Join-Path $repo 'alist.credentials.json'))) {
    throw "找不到凭据文件: $(Join-Path $repo 'alist.credentials.json')"
}
$ps = (Get-Command powershell.exe).Source

# ---- 常驻调度器
$daemonArgs = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$daemon`" -ConfigFile `"$ConfigFile`""
schtasks /create /tn 'Reelcache-Daemon' /sc ONSTART /ru "$env:USERNAME" /rl HIGHEST /f `
    /tr "$ps $daemonArgs" | Out-Null
if ($LASTEXITCODE -ne 0) { throw "创建 Reelcache-Daemon 失败" }
Write-Host "  ✓ Reelcache-Daemon（开机自启，常驻调度）" -ForegroundColor Green

# ---- 单次下载（兜底）
$syncArgs = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$cycle`" -ConfigFile `"$ConfigFile`""
schtasks /create /tn 'Reelcache-Sync' /sc ONCE /st 00:00 /ru "$env:USERNAME" /rl HIGHEST /f `
    /tr "$ps $syncArgs" | Out-Null
if ($LASTEXITCODE -ne 0) { throw "创建 Reelcache-Sync 失败" }
Write-Host "  ✓ Reelcache-Sync（单次下载兜底入口）" -ForegroundColor Green

Write-Host ""
Write-Host "下一步：" -ForegroundColor Cyan
Write-Host "  1) 启动常驻调度:  schtasks /run /tn Reelcache-Daemon"
Write-Host "  2) 启动控制台:    node web\server.mjs"
Write-Host "  3) 打开:          http://127.0.0.1:8088"