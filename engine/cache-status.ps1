# 影片缓存 —— 状态查看
[CmdletBinding()]
param([string]$ConfigFile = '', [switch]$Detail)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
if ([string]::IsNullOrEmpty($here)) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
. (Join-Path $here 'cache-lib.ps1')

$cfg = Get-CacheConfig -Path $ConfigFile
$catalog = Read-Catalog -Config $cfg

$dlDir = Join-Path $cfg.stateDir 'dl'
$partsDir = Join-Path $cfg.cacheRoot 'parts'
$partFiles = @(Get-ChildItem -LiteralPath $partsDir -File -Filter '*.part' -ErrorAction SilentlyContinue)

$done = @($catalog.Values | Where-Object { $_.state -eq 'done' })
$downloading = @($catalog.Values | Where-Object { $_.state -eq 'downloading' })
$pending = @($catalog.Values | Where-Object { $_.state -eq 'pending' })
$failed = @($catalog.Values | Where-Object { $_.state -eq 'failed' })

$doneBytes = 0L
foreach ($e in $done) {
    if (Test-Path -LiteralPath ([string]$e.localPath)) { $doneBytes += (Get-Item -LiteralPath ([string]$e.localPath)).Length }
}
$partBytes = 0L
foreach ($p in $partFiles) { $partBytes += $p.Length }
# .part 是稀疏文件，Length 是逻辑大小；真正下了多少看 .done
$dlDoneBytes = 0L
Get-ChildItem -LiteralPath $dlDir -File -Filter '*.done' -ErrorAction SilentlyContinue | ForEach-Object {
    try { $dlDoneBytes += [long]((Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8).Trim()) } catch { }
}

Write-Host '=== 影片缓存状态 ===' -ForegroundColor Cyan
Write-Host ("缓存目录 : {0}" -f $cfg.contentDir)
Write-Host ("已完成   : {0} 部，{1}" -f $done.Count, (Format-Size $doneBytes))
Write-Host ("下载中   : {0} 部（已下载 {1} / 目标 {2}）" -f $downloading.Count, (Format-Size $dlDoneBytes), (Format-Size $partBytes))
Write-Host ("排队中   : {0} 部" -f $pending.Count)
Write-Host ("失败     : {0} 部" -f $failed.Count)
Write-Host ("容量上限 : {0} GB    保留期: {1} 天" -f $cfg.maxCacheGB, $cfg.retentionDays)

$drive = (Split-Path -Qualifier $cfg.contentDir).TrimEnd(':')
$spaceInfo = Get-FreeSpaceInfo -Path ([string]$cfg.contentDir) -Drive $drive
if ($null -eq $spaceInfo) {
    Write-Host ("{0} 盘剩余: 无法读取（请检查服务账户对 {1} 的访问权限）" -f $drive, $cfg.contentDir)
} else {
    Write-Host ("{0} 盘剩余: {1}" -f $drive, (Format-Size ([long]$spaceInfo.Free)))
}
Write-Host ''

if ($catalog.Count -eq 0) {
    Write-Host '（还没有任何缓存任务）' -ForegroundColor DarkGray
    exit 0
}

$rows = @()
foreach ($e in ($catalog.Values | Sort-Object -Property @{ Expression = { if ($_.lastPlayed) { [datetime]$_.lastPlayed } else { [datetime]'2000-01-01' } }; Descending = $true })) {
    $pct = ''
    if ($e.state -eq 'done') { $pct = '100%' }
    $lp = ''
    if ($e.lastPlayed) { try { $lp = ([datetime]$e.lastPlayed).ToString('MM-dd HH:mm') } catch { } }
    $src = '播放'
    if ($e.PSObject.Properties.Name -contains 'source') {
        switch ([string]$e.source) {
            'watchlist'    { $src = '片单' }
            'series-ahead' { $src = '追剧' }
            default        { $src = '播放' }
        }
    }
    $rows += [pscustomobject]@{
        状态   = $e.state
        来源   = $src
        大小   = if ($e.size -gt 0) { Format-Size ([double]$e.size) } else { '-' }
        最近播放 = $lp
        文件   = [System.IO.Path]::GetFileName([string]$e.vpath)
        重试   = $e.failCount
        下次尝试 = if ($e.nextAttemptAt) { ([datetime]$e.nextAttemptAt).ToString('HH:mm') } else { '' }
    }
}
$rows | Format-Table -AutoSize -Wrap

if ($Detail) {
    Write-Host '--- 详细 ---' -ForegroundColor DarkGray
    foreach ($e in $catalog.Values) {
        Write-Host ("{0}`n  {1}`n  -> {2}" -f $e.vpath, $e.state, $e.localPath) -ForegroundColor DarkGray
    }
}

$logPath = Join-Path $cfg.stateDir 'cache.log'
if (Test-Path -LiteralPath $logPath) {
    Write-Host ''
    Write-Host '--- 最近 15 条日志 ---' -ForegroundColor DarkGray
    Get-Content -LiteralPath $logPath -Tail 15 -Encoding UTF8 | ForEach-Object { Write-Host $_ -ForegroundColor DarkGray }
}
