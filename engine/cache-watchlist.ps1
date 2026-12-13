# 影片缓存 —— 片单管理
#
# 片单里的片子会被当作「高优先级」任务，空闲时优先下载，下完自动从片单摘除。
# 路径必须是 /media 下的真路径（和你在电视上看到的完全一致）。
[CmdletBinding()]
param(
    [string[]]$Add = @(),
    [string[]]$Remove = @(),
    [string]$FromFile = '',
    [switch]$Clear,
    [switch]$List,
    [string]$ListDir = '',
    [string]$ConfigFile = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
if ([string]::IsNullOrEmpty($here)) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
. (Join-Path $here 'cache-lib.ps1')

$cfg = Get-CacheConfig -Path $ConfigFile
Initialize-CacheDirs -Config $cfg

$items = @(Read-Watchlist -Config $cfg)
$catalog = Read-Catalog -Config $cfg
$changed = $false

function Test-VPath([string]$vp) {
    if ([string]::IsNullOrWhiteSpace($vp)) { return $null }
    $vp = $vp.Trim().TrimEnd('/')
    if (-not $vp.StartsWith($cfg.sourceMount + '/')) {
        Write-Host ("  跳过（不在 {0} 下）: {1}" -f $cfg.sourceMount, $vp) -ForegroundColor Yellow
        return $null
    }
    return $vp
}

# ---- 列举某个目录，方便挑片子
if (-not [string]::IsNullOrWhiteSpace($ListDir)) {
    $entries = @(Invoke-AlistFsList -Config $cfg -Path $ListDir)
    if ($entries.Count -eq 0) { Write-Host "目录为空或读取失败: $ListDir" -ForegroundColor Yellow; exit 0 }
    Write-Host ("目录 {0}：" -f $ListDir) -ForegroundColor Cyan
    $i = 0
    foreach ($e in ($entries | Sort-Object name)) {
        $i++
        $flag = if ($e.is_dir) { '[目录]' } else { ('{0,9}' -f (Format-Size ([double]$e.size))) }
        Write-Host ("  {0,3}. {1}  {2}" -f $i, $flag, $e.name)
    }
    Write-Host ''
    Write-Host '把它想加的完整路径加到片单：' -ForegroundColor DarkGray
    Write-Host ("  .\cache-watchlist.ps1 -Add '" + $ListDir.TrimEnd('/') + "/<文件名>'") -ForegroundColor DarkGray
    exit 0
}

# ---- 清空
if ($Clear) {
    $items = @()
    $changed = $true
    Write-Host '片单已清空' -ForegroundColor Yellow
}

# ---- 从文件批量加
if (-not [string]::IsNullOrWhiteSpace($FromFile)) {
    if (-not (Test-Path -LiteralPath $FromFile)) { throw "找不到文件: $FromFile" }
    foreach ($line in (Get-Content -LiteralPath $FromFile -Encoding UTF8)) {
        $vp = Test-VPath $line
        if ($null -eq $vp) { continue }
        if (@($items | Where-Object { $_.vpath -eq $vp }).Count -gt 0) { continue }
        $items += [pscustomobject]@{ vpath = $vp; addedAt = (Get-Date).ToString('o') }
        $changed = $true
        Write-Host ("  + {0}" -f $vp) -ForegroundColor Green
    }
}

# ---- 加
foreach ($raw in $Add) {
    $vp = Test-VPath $raw
    if ($null -eq $vp) { continue }
    if (@($items | Where-Object { $_.vpath -eq $vp }).Count -gt 0) {
        Write-Host ("  已存在: {0}" -f $vp) -ForegroundColor DarkGray
        continue
    }
    $items += [pscustomobject]@{ vpath = $vp; addedAt = (Get-Date).ToString('o') }
    $changed = $true
    Write-Host ("  + {0}" -f $vp) -ForegroundColor Green
}

# ---- 删
foreach ($raw in $Remove) {
    $vp = Test-VPath $raw
    if ($null -eq $vp) { continue }
    $before = $items.Count
    $items = @($items | Where-Object { $_.vpath -ne $vp })
    if ($items.Count -lt $before) {
        $changed = $true
        Write-Host ("  - {0}" -f $vp) -ForegroundColor Yellow
    } else {
        Write-Host ("  片单里没有: {0}" -f $vp) -ForegroundColor DarkGray
    }
}

if ($changed) { Save-Watchlist -Config $cfg -Items $items }

# ---- 显示
Write-Host ''
Write-Host '=== 片单 ===' -ForegroundColor Cyan
if ($items.Count -eq 0) {
    Write-Host '  （空）' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '加片子的两种方式：' -ForegroundColor DarkGray
    Write-Host "  .\cache-watchlist.ps1 -Add '/media/影视/xxx/xxx.mkv'" -ForegroundColor DarkGray
    Write-Host "  .\cache-watchlist.ps1 -ListDir '/media/影视'    # 先看目录里有什么" -ForegroundColor DarkGray
    exit 0
}

$rows = @()
foreach ($w in $items) {
    $vp = [string]$w.vpath
    $state = '排队中'
    if ($catalog.ContainsKey($vp)) {
        $st = [string]$catalog[$vp].state
        $state = switch ($st) {
            'done'        { '已下完' }
            'downloading' { '下载中' }
            'pending'     { '排队中' }
            'failed'      { '失败重试' }
            default       { $st }
        }
    }
    $rows += [pscustomobject]@{
        状态 = $state
        文件 = [System.IO.Path]::GetFileName($vp)
        路径 = $vp
    }
}
$rows | Format-Table -AutoSize -Wrap
Write-Host '片单里的任务优先级最高，会在没人看片时优先下载。' -ForegroundColor DarkGray
