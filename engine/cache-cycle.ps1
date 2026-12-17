# 缓存编排器：每轮挑最多 maxConcurrentTasks 部片子，各起一个子进程同时下。
#
# 为什么用子进程而不是在同一个进程里并发：
#   下载引擎已经是「一个文件 + 若干 runspace 分块」，再在里面套多文件会很难维护。
#   每个子进程跑一部片子，用文件级锁互斥，天然隔离，崩一个不影响另一个。
[CmdletBinding()]
param(
    [string]$ConfigFile = '',
    [int]$RunSeconds = 0,
    [switch]$WhatIfPick
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
if ([string]::IsNullOrEmpty($here)) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
. (Join-Path $here 'cache-lib.ps1')

$cfg = Get-CacheConfig -Path $ConfigFile
Initialize-CacheDirs -Config $cfg

$syncScript = Join-Path $here 'cache-sync.ps1'
$runSec = $RunSeconds
if ($runSec -le 0) { $runSec = [int]$cfg.runSecondsPerCycle }

# ---- 1. 先做一次纯入队（-OnlyQueue 不取全局锁，可以并发跑）
try {
    & $syncScript -OnlyQueue -ConfigFile $ConfigFile | Out-Null
} catch {
    Write-CacheLog -Config $cfg -Level 'WARN' -Message ('入队阶段出错: ' + $_.Exception.Message)
}

# ---- 2. 挑任务
$catalog = Read-Catalog -Config $cfg
$now = Get-Date
$maxTasks = 1
if ($cfg.PSObject.Properties.Name -contains 'maxConcurrentTasks') { $maxTasks = [int]$cfg.maxConcurrentTasks }
if ($maxTasks -lt 1) { $maxTasks = 1 }
if ($maxTasks -gt 6) { $maxTasks = 6 }

$totalMbps = 0
if ($cfg.PSObject.Properties.Name -contains 'maxTotalMbps') { $totalMbps = [int]$cfg.maxTotalMbps }

$cands = @($catalog.Values | Where-Object {
    ($_.state -eq 'pending' -or $_.state -eq 'downloading') -and
    ($null -eq $_.nextAttemptAt -or [string]$_.nextAttemptAt -eq '' -or [datetime]$_.nextAttemptAt -le $now)
} | Sort-Object -Property `
    @{ Expression = { [int]$_.priority }; Descending = $true },
    @{ Expression = { if ($_.lastPlayed) { [datetime]$_.lastPlayed } else { [datetime]'2000-01-01' } }; Descending = $true },
    @{ Expression = { if ($_.lastQueued) { [datetime]$_.lastQueued } else { [datetime]'2000-01-01' } }; Descending = $true })

$picked = @($cands | Select-Object -First $maxTasks)
if ($picked.Count -eq 0) {
    # 空闲日志限流：5 分钟内只记一次，避免空闲时每天刷 20 MB 日志
    $idleMark = Join-Path $cfg.stateDir 'last-idle-log.txt'
    $shouldLog = $true
    if (Test-Path -LiteralPath $idleMark) {
        try { if (((Get-Date) - (Get-Item -LiteralPath $idleMark).LastWriteTime).TotalMinutes -lt 5) { $shouldLog = $false } } catch { }
    }
    if ($shouldLog) {
        Write-CacheLog -Config $cfg -Message ("本轮没有可下载的任务（候选 {0} 个，可能都在退避/暂停/已完成）" -f $cands.Count)
        try { [System.IO.File]::WriteAllText($idleMark, (Get-Date).ToString('o')) } catch { }
    }
    exit 0
}

if ($WhatIfPick) {
    '可下载任务 {0} 个，本轮选中 {1} 个（maxConcurrentTasks={2}）:' -f $cands.Count, $picked.Count, $maxTasks
    $picked | ForEach-Object { '  [{0}] {1}' -f $_.state, [System.IO.Path]::GetFileName([string]$_.vpath) }
    exit 0
}

# 限速：总上限按并行数均分，各子进程自己去限
$perMbps = 0
if ($totalMbps -gt 0) {
    $perMbps = [int][Math]::Floor($totalMbps / $picked.Count)
    if ($perMbps -lt 1) { $perMbps = 1 }
}

Write-CacheLog -Config $cfg -Message ("编排: 选中 {0} 部并发（上限 {1}）, 每部限速 {2} Mbps, 每轮 {3}s" -f $picked.Count, $maxTasks, $perMbps, $runSec)

# ---- 3. 起子进程
$procs = @()
foreach ($t in $picked) {
    $vp = [string]$t.vpath
    # 该任务是否已有下载进程在跑（锁被占用）→ 跳过，避免每 2 秒重复起一个
    $lkPath = Join-Path $cfg.stateDir ('lock-task-' + (Get-ShortHash $vp) + '.lck')
    $busy = $false
    try {
        $fsLock = [System.IO.File]::Open($lkPath, 'OpenOrCreate', 'ReadWrite', 'None')
        $fsLock.Close()
    } catch { $busy = $true }
    if ($busy) { continue }
    # 把 vpath 写进 UTF-8 文件再传路径——中文路径直接放命令行会变成 ???
    $argFile = Join-Path $cfg.stateDir ('task-' + (Get-ShortHash $vp) + '.arg')
    [System.IO.File]::WriteAllText($argFile, $vp, (New-Object System.Text.UTF8Encoding($false)))
    $argList = @(
        '-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass',
        '-File', ('"' + $syncScript + '"'),
        '-TaskFile', ('"' + $argFile + '"'),
        '-RunSeconds', [string]$runSec
    )
    # 必须把当前配置路径传给子进程：cache-sync 默认只读 engine\cache-config.json，
    # 标准安装把 cache-config.json 放在仓库根时会读不到。
    if (-not [string]::IsNullOrWhiteSpace($ConfigFile)) {
        $argList += @('-ConfigFile', ('"' + $ConfigFile + '"'))
    }
    if ($perMbps -gt 0) { $argList += @('-MaxMbps', [string]$perMbps) }
    try {
        $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -PassThru -WindowStyle Hidden
        $procs += $p
    } catch {
        Write-CacheLog -Config $cfg -Level 'WARN' -Message ('启动下载进程失败: ' + $_.Exception.Message)
    }
}

if ($procs.Count -eq 0) { exit 0 }

# 起完就返回，不阻塞守护进程；2 秒后下一轮会继续挑新任务，
# 所以中途加入的片子不用等当前这部下完。
# 等 3 秒是给子进程时间去拿任务锁，避免下一轮误判为"空闲"而重复启动。
Start-Sleep -Seconds 3
Write-CacheLog -Config $cfg -Message ("编排完成: {0} 个子进程（已启动，不等待）" -f $procs.Count)