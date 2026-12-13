# 缓存守护进程：常驻，不停跑「编排器 → 下载子进程」，跑完立刻接下一轮。
#
# 为什么不再用「每 2 分钟触发一次计划任务」：
#   那样每轮之间会有 20~60 秒空档（等触发 + 进程启动 + 播放预检 + 编排器等待）。
#   改成常驻循环后，空档只剩休眠的 2 秒。
[CmdletBinding()]
param(
    [string]$ConfigFile = '',
    [int]$RunSeconds = 0,
    [int]$IdleSleep = 10
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
if ([string]::IsNullOrEmpty($here)) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
. (Join-Path $here 'cache-lib.ps1')

$cfg = Get-CacheConfig -Path $ConfigFile
$cycle = Join-Path $here 'cache-cycle.ps1'

# 单实例：守护进程只允许一个
$daemonLock = Enter-NamedLock -Config $cfg -Name 'daemon'
if ($null -eq $daemonLock) {
    Write-CacheLog -Config $cfg -Level 'WARN' -Message '已有缓存守护进程在跑，本次退出'
    exit 0
}

Write-CacheLog -Config $cfg -Message ("缓存守护进程启动 (pid={0})" -f $PID)

try {
    while ($true) {
        try {
            & $cycle -ConfigFile $ConfigFile -RunSeconds $RunSeconds | Out-Null
        } catch {
            Write-CacheLog -Config $cfg -Level 'WARN' -Message ('编排异常: ' + $_.Exception.Message)
            Start-Sleep -Seconds 10
        }
        # 空转：每秒检查一次「立即下载」旗标，命中就立刻再来一轮。
        # 这样空闲轮询间隔是 $IdleSleep 秒（不刷日志），但按钮响应不超过 1 秒。
        $flag = Join-Path $cfg.stateDir 'run-now.flag'
        $fired = $false
        for ($s = 0; $s -lt $IdleSleep; $s++) {
            if (Test-Path -LiteralPath $flag) {
                Remove-Item -LiteralPath $flag -Force -ErrorAction SilentlyContinue
                $fired = $true
                break
            }
            Start-Sleep -Seconds 1
        }
        if ($fired) { continue }
    }
}
finally {
    Exit-CacheLock -Handle $daemonLock
    Write-CacheLog -Config $cfg -Message '缓存守护进程退出'
}
