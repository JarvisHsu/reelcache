# 影片缓存 —— 清理（保留期 + 容量上限双重淘汰）
#
#   规则 1：lastPlayed 超过 retentionDays 天没用过 → 删
#   规则 2：总量超过 maxCacheGB → 按 lastPlayed 从旧到新删，直到低于上限
#   两条规则都只删「已完成」的缓存文件，不动 .part 和下载状态
[CmdletBinding()]
param(
    [string]$ConfigFile = '',
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
if ([string]::IsNullOrEmpty($here)) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
. (Join-Path $here 'cache-lib.ps1')

$cfg = Get-CacheConfig -Path $ConfigFile
# -DryRun 必须纯只读：不建目录、不抢锁、不写日志、不改路径
$lock = $null
if (-not $DryRun) {
    Initialize-CacheDirs -Config $cfg
    $lock = Enter-CacheLock -Config $cfg
    if ($null -eq $lock) {
        Write-CacheLog -Config $cfg -Level 'WARN' -Message '另一轮正在运行，清理跳过'
        exit 0
    }
}

try {
    $catalog = Read-Catalog -Config $cfg
    # 迁移历史遗留的不安全 localPath（如尾部点号目录），清理前先保证路径可用（DryRun 只报告不迁移）
    $fixedPaths = Repair-CatalogLocalPaths -Config $cfg -Catalog $catalog -DryRun:$DryRun
    # 自愈：done 条目 size 与磁盘不符时以磁盘为准
    $healed = 0
    foreach ($hk in @($catalog.Keys)) {
        $he = $catalog[$hk]
        if ($he.state -ne 'done') { continue }
        $hlp = [string]$he.localPath
        if (-not (Test-FileLong $hlp)) { continue }
        $hreal = Get-FileLengthLong $hlp
        if ([long]$he.size -ne $hreal) { $he.size = $hreal; $healed++ }
    }
    if ($healed -gt 0) { Write-CacheLog -Config $cfg -Message ("自愈修正 size: {0} 条" -f $healed) -NoFile:$DryRun }

    $now = Get-Date
    $cutoff = $now.AddDays(-1 * [int]$cfg.retentionDays)

    $deleted = @()
    $freedBytes = 0L

    # ---- 规则 1：过期
    foreach ($key in @($catalog.Keys)) {
        $e = $catalog[$key]
        if ($e.state -ne 'done') { continue }
        $lp = $null
        if ($e.lastPlayed) { try { $lp = [datetime]$e.lastPlayed } catch { $lp = $null } }
        if ($null -eq $lp -or $lp -gt $cutoff) { continue }

        $p = [string]$e.localPath
        $sz = 0L
        if (Test-FileLong $p) {
            $sz = Get-FileLengthLong $p
            if (-not $DryRun) {
                Remove-FileLong $p
                [void](Remove-VideoSidecarsLong -VideoPath $p)
            }
            $deleted += [pscustomobject]@{ Path = $p; Size = $sz; Reason = ('超过 {0} 天未播放' -f $cfg.retentionDays) }
            $freedBytes += $sz
        }
        if (-not $DryRun) { $catalog.Remove($key) }
    }

    # ---- 规则 3：网盘源已删除（可选，cleanupDeletedSource=true）
    # 删了网盘源之后不必再等 retentionDays 天。只信 AList 的明确答复（列目录成功但文件不在 / 目录 object not found）；
    # 超时、网络错误等一律当不确定跳过（宁可漏删，不能因 AList 抽风误删本地缓存）。
    if ($cfg.PSObject.Properties.Name -contains 'cleanupDeletedSource' -and [bool]$cfg.cleanupDeletedSource) {
        $sm = [string]$cfg.sourceMount
        $donePath = @{}
        foreach ($dd in $deleted) { $donePath[[string]$dd.Path] = $true }
        $byDir = @{}
        foreach ($key in @($catalog.Keys)) {
            $e = $catalog[$key]
            if ($e.state -ne 'done') { continue }
            if ($sm -eq '' -or -not ([string]$key).StartsWith($sm + '/')) { continue }
            $lp3 = [string]$e.localPath
            if (-not (Test-FileLong $lp3)) { continue }
            if ($donePath.ContainsKey($lp3)) { continue }
            $idx = ([string]$key).LastIndexOf('/')
            if ($idx -le 0) { continue }
            $d3 = ([string]$key).Substring(0, $idx)
            if (-not $byDir.ContainsKey($d3)) { $byDir[$d3] = @() }
            $byDir[$d3] += [string]$key
        }
        foreach ($d3 in @($byDir.Keys)) {
            $st = Invoke-AlistDirState -Config $cfg -Path $d3
            if ($st.State -eq 'error') {
                Write-CacheLog -Config $cfg -Level 'WARN' -Message ("源存在性检查失败，跳过该目录（不删）: {0}" -f $d3) -NoFile:$DryRun
                continue
            }
            foreach ($key in @($byDir[$d3])) {
                $leaf = ([string]$key).Substring($d3.Length + 1)
                $gone = ($st.State -eq 'notfound') -or ($st.State -eq 'ok' -and (@($st.Names) -notcontains $leaf))
                if (-not $gone) { continue }
                $e = $catalog[$key]
                $p3 = [string]$e.localPath
                $sz3 = Get-FileLengthLong $p3
                if (-not $DryRun) {
                    Remove-FileLong $p3
                    [void](Remove-VideoSidecarsLong -VideoPath $p3)
                    $catalog.Remove($key)
                }
                $deleted += [pscustomobject]@{ Path = $p3; Size = $sz3; Reason = '源文件已删除' }
                $freedBytes += $sz3
            }
        }
    }

    # ---- 规则 2：容量上限
    $doneEntries = @()
    foreach ($key in @($catalog.Keys)) {
        $e = $catalog[$key]
        if ($e.state -ne 'done') { continue }
        $p = [string]$e.localPath
        if (-not (Test-FileLong $p)) { continue }
        $sz = Get-FileLengthLong $p
        # C 方案淘汰序：已播放的先删（按最久没播），未播放的按最早下载
        $played = $false
        $lp = [datetime]'2000-01-01'
        if ($e.lastPlayed) {
            try { $lp = [datetime]$e.lastPlayed; $played = $true } catch { }
        }
        if (-not $played -and $e.completedAt) {
            try { $lp = [datetime]$e.completedAt } catch { }
        }
        $doneEntries += [pscustomobject]@{ Key = $key; Entry = $e; Path = $p; Size = $sz; PlayedGroup = $(if ($played) { 0 } else { 1 }); PlayedTime = $lp }
    }

    $total = 0L
    foreach ($d in $doneEntries) { $total += $d.Size }
    $capBytes = [double]$cfg.maxCacheGB * 1GB

    foreach ($d in ($doneEntries | Sort-Object -Property PlayedGroup, PlayedTime)) {
        if ($total -le $capBytes) { break }
        if (-not $DryRun) {
            Remove-FileLong $d.Path
            [void](Remove-VideoSidecarsLong -VideoPath $d.Path)
            $catalog.Remove($d.Key)
        }
        $deleted += [pscustomobject]@{ Path = $d.Path; Size = $d.Size; Reason = ('超出容量上限 {0} GB' -f $cfg.maxCacheGB) }
        $total -= $d.Size
        $freedBytes += $d.Size
    }

    # ---- 失效条目：文件没了
    foreach ($key in @($catalog.Keys)) {
        $e = $catalog[$key]
        if ($e.state -ne 'done') { continue }
        if (-not (Test-FileLong ([string]$e.localPath))) {
            if (-not $DryRun) { $catalog.Remove($key) }
            Write-CacheLog -Config $cfg -Level 'WARN' -Message ("缓存文件已不存在，移除条目: {0}" -f $key) -NoFile:$DryRun
        }
    }

    # ---- 孤儿 part：不在 catalog 里的下载残片，2 天没动过就删
    # 多盘时每个根各有自己的 parts 目录，孤儿残片要逐个目录扫
    $partsDirs = @(Join-Path $cfg.cacheRoot 'parts')
    foreach ($cr0 in (Get-CacheRoots -Config $cfg)) {
        if ($cr0.PSObject.Properties.Name -contains 'partsDir' -and -not [string]::IsNullOrWhiteSpace([string]$cr0.partsDir)) { $partsDirs += [string]$cr0.partsDir }
    }
    $partsDirs = @($partsDirs | Select-Object -Unique)
    foreach ($partsDir in $partsDirs) {
        if (-not (Test-Path -LiteralPath $partsDir)) { continue }
        $liveHashes = @{}
        $md5 = [System.Security.Cryptography.MD5]::Create()
        foreach ($key in @($catalog.Keys)) {
            $h = [System.BitConverter]::ToString(
                $md5.ComputeHash([Text.Encoding]::UTF8.GetBytes([string]$key))).Replace('-', '').ToLower()
            $liveHashes[$h] = $true
        }
        foreach ($pf in @(Get-ChildItem -LiteralPath $partsDir -File -Filter '*.part' -ErrorAction SilentlyContinue)) {
            if ($liveHashes.ContainsKey($pf.BaseName)) { continue }
            if ($pf.LastWriteTime -gt $now.AddDays(-2)) { continue }
            if (-not $DryRun) { Remove-Item -LiteralPath $pf.FullName -Force }
            $deleted += [pscustomobject]@{ Path = $pf.FullName; Size = $pf.Length; Reason = '孤儿下载残片' }
            $freedBytes += $pf.Length
        }
    }

    # ---- 孤儿字幕: 目录里只剩字幕(无视频/其它文件), 删掉(DryRun 只报告)
    $root2 = [System.IO.Path]::GetFullPath($cfg.contentDir).TrimEnd('\')
    $dirTree = @(Get-DirTreeLong -Root $root2)
    foreach ($dir in $dirTree) {
        try {
            $entes = @(Get-ChildEntriesLong -Path $dir)
            if ($entes.Count -eq 0) { continue }
            $onlySubs = $true
            foreach ($x in $entes) {
                if ($x.IsDir) { $onlySubs = $false; break }
                $xext = [System.IO.Path]::GetExtension([string]$x.Name).ToLower()
                if ($script:CacheSubtitleExts -notcontains $xext) { $onlySubs = $false; break }
            }
            if (-not $onlySubs) { continue }
            foreach ($x in $entes) {
                $xsz = Get-FileLengthLong ([string]$x.FullName)
                if (-not $DryRun) { Remove-FileLong ([string]$x.FullName) }
                $deleted += [pscustomobject]@{ Path = [string]$x.FullName; Size = $xsz; Reason = 'orphan subtitle' }
                $freedBytes += $xsz
            }
        } catch { }
    }

    if ($deleted.Count -gt 0) {
        foreach ($d in $deleted) {
            Write-CacheLog -Config $cfg -Message ("删除 {0}  [{1}]  {2}" -f $d.Path, (Format-Size $d.Size), $d.Reason) -NoFile:$DryRun
        }
    }
    # 清掉删除后留下的空目录 (长路径安全; dirTree 已跳过 junction/符号链接)
    foreach ($d in $dirTree) {
        try {
            $entes = @(Get-ChildEntriesLong -Path $d)
            if ($entes.Count -eq 0 -and -not $DryRun) { [System.IO.Directory]::Delete((ConvertTo-LongPath $d), $false) }
        } catch { }
    }

    Write-CacheLog -Config $cfg -Message ("清理完成：删除 {0} 个，释放 {1}，当前占用 {2}" -f $deleted.Count, (Format-Size $freedBytes), (Format-Size $total)) -NoFile:$DryRun

    if (-not $DryRun) { Save-Catalog -Config $cfg -Catalog $catalog }

    if ($deleted.Count -eq 0) { Write-Output '没有需要清理的文件' }
    else { $deleted | Format-Table -AutoSize }
}
finally {
    Exit-CacheLock -Handle $lock
}
