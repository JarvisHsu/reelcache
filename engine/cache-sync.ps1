# 影片缓存 —— 主循环（扫描播放 → 入队 → 分片下载一小段就退出，可续传）
#
# 设计要点：
#   1) 播放检测：只认 AList 日志里「非本机客户端 GET 视频文件」，避免把浏览目录当成播放
#   2) 下载用「预分配 + 每连接独占连续块 + 每块进度文件」，避免像旧脚本那样最后再合并一遍 37GB
#   3) 每次只跑 runSecondsPerCycle 秒就退出，靠计划任务反复拉起，天然抗崩溃、随时可停
#   4) 有远端客户端在连 5244 超过 30 秒就认为在播放，主动让路
[CmdletBinding()]
param(
    [string]$ConfigFile = '',
    [string[]]$QueuePath = @(),
    [switch]$OnlyQueue,
    [switch]$IgnorePlayback,
    [int]$RunSeconds = 0,
    [string]$TaskPath = '',
    [string]$TaskFile = '',
    [int]$MaxMbps = 0,
    # 用户手动点「立即下载」时用：不受低速阈值打断、不写退避
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
if ([string]::IsNullOrEmpty($here)) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
. (Join-Path $here 'cache-lib.ps1')

$cfg = Get-CacheConfig -Path $ConfigFile
# watchlistPriority 缺省（旧配置 / 按文档手写的最小配置）时按 10 处理，
# 否则 StrictMode 下读取不存在的属性会直接抛异常
$watchPriority = 10
if ($cfg.PSObject.Properties.Name -contains 'watchlistPriority') { $watchPriority = [int]$cfg.watchlistPriority }
Initialize-CacheDirs -Config $cfg

# .NET 默认每个主机只允许 2 个并发连接（ServicePointManager.DefaultConnectionLimit=2）。
# 分块下载开了 N 路，但真正同时在飞的只有 2 条 TCP，速度被死死卡住（实测只有 ~180 KB/s）。
# 这里把上限放开到 连接数×2，让 16 路分块真的并行。
try {
    $want = [Math]::Max(32, ([int]$cfg.maxConcurrentDownloads * 2))
    [System.Net.ServicePointManager]::DefaultConnectionLimit = $want
    [System.Net.ServicePointManager]::Expect100Continue = $false
} catch { }
# 中文路径不能走命令行传参（PS5.1 会变成 ???），改为从 UTF-8 文件读取
if (-not [string]::IsNullOrWhiteSpace($TaskFile)) {
    try { $TaskPath = (Get-Content -LiteralPath $TaskFile -Raw -Encoding UTF8).Trim() } catch { }
}
# 启动埋点：只在真正下载时记，-OnlyQueue 的队列扫描不记（否则空闲时每 10 秒一行噪音）
if (-not $OnlyQueue) {
    Write-CacheLog -Config $cfg -Message ("sync 启动 pid={0} runSec={1} ignorePlayback={2} task={3}" -f $PID, $RunSeconds, $IgnorePlayback.IsPresent, $(if ([string]::IsNullOrWhiteSpace($TaskPath)) { '(全部)' } else { [System.IO.Path]::GetFileName($TaskPath) }))
}

$lock = $null
if (-not $OnlyQueue) {
    if (-not [string]::IsNullOrWhiteSpace($TaskPath)) {
        # 指定了单部片子 -> 用这把文件专属锁，允许多部片子同时下
        $lock = Enter-NamedLock -Config $cfg -Name ('task-' + (Get-ShortHash $TaskPath))
    } else {
        $lock = Enter-CacheLock -Config $cfg
    }
    if ($null -eq $lock) {
        Write-CacheLog -Config $cfg -Level 'WARN' -Message '上一轮还在跑，本轮跳过'
        exit 0
    }
}

$task = $null
try {
    $runSec = $RunSeconds
    if ($runSec -le 0) { $runSec = [int]$cfg.runSecondsPerCycle }

    $catalog = Read-Catalog -Config $cfg
    $fixedPaths = Repair-CatalogLocalPaths -Config $cfg -Catalog $catalog
    if ($fixedPaths -gt 0) { Save-Catalog -Config $cfg -Catalog $catalog }

    # 快照「用户可改的字段」，写盘时用来判断这一轮期间用户有没有动过
    $script:catalogOriginal = @{}
    foreach ($k0 in @($catalog.Keys)) {
        $e0 = $catalog[$k0]
        $script:catalogOriginal[$k0] = [pscustomobject]@{
            state    = [string]$e0.state
            priority = [int]$e0.priority
        }
    }

    # ---- 片单：用户预先声明「想看」的片子，优先级最高
    $watchItems = @(Read-Watchlist -Config $cfg)
    if ($watchItems.Count -gt 0) {
        $remain = @()
        $tombWatch = Read-Tombstones -Config $cfg
        $tombDirty = $false
        foreach ($w in $watchItems) {
            $wv = [string]$w.vpath
            if ([string]::IsNullOrWhiteSpace($wv)) { continue }
            # 用户手动加回片单 = 明确表示要，撤销之前的取消墓碑
            if ($tombWatch.ContainsKey($wv)) {
                $tombWatch.Remove($wv)
                $tombDirty = $true
            }
            $wlocal = Get-CacheLocalPath -Config $cfg -VPath $wv
            if ($null -eq $wlocal) { continue }
            if ($catalog.ContainsKey($wv)) {
                $we = $catalog[$wv]
                if ($we.state -eq 'done') { continue }        # 已下完，从片单摘除
                if ([int]$we.priority -lt $watchPriority) { $we.priority = $watchPriority }
                $we.source = 'watchlist'
                if ($we.state -eq 'failed') { $we.state = 'pending'; $we.nextAttemptAt = $null; $we.failCount = 0 }
            } else {
                $we = New-CatalogEntry -VPath $wv -LocalPath $wlocal -Priority $watchPriority -Source 'watchlist'
                $catalog[$wv] = $we
                Write-CacheLog -Config $cfg -Message ("片单加入: {0}" -f $wv)
            }
            $remain += $w
        }
        if ($tombDirty) { Save-Tombstones -Config $cfg -Map $tombWatch }
        if ($remain.Count -ne $watchItems.Count) { Save-Watchlist -Config $cfg -Items $remain }
    }

    # 附带下载外挂字幕：同目录、同片名主干、字幕扩展名。
    # 目标文件名 = 视频名（含【本地】后缀）的主干 + 字幕剩余部分，保证播放器能自动匹配。
    $subtitleExts = @('.ass', '.srt', '.ssa', '.sup', '.idx', '.sub')
    function Save-Sidecars {
        param([string]$VPath, [string]$FinalPath)
        try {
            $sfx = ''
            if ($cfg.PSObject.Properties.Name -contains 'localNameSuffix') { $sfx = [string]$cfg.localNameSuffix }
            $parts = $VPath -split '/'
            if ($parts.Count -lt 2) { return }
            $srcDir = ($parts[0..($parts.Count - 2)]) -join '/'
            $srcBase = [System.IO.Path]::GetFileNameWithoutExtension($parts[-1])
            $finalDir = Split-Path -Parent $FinalPath
            $entries = @(Invoke-AlistFsList -Config $cfg -Path $srcDir)
            if ($entries.Count -eq 0) { return }
            foreach ($e in $entries) {
                if ($e.is_dir) { continue }
                $nm = [string]$e.name
                $ext = [System.IO.Path]::GetExtension($nm).ToLower()
                if ($subtitleExts -notcontains $ext) { continue }
                if (-not $nm.StartsWith($srcBase, [StringComparison]::OrdinalIgnoreCase)) { continue }
                $targetName = $srcBase + $sfx + $nm.Substring($srcBase.Length)
                $target = Join-Path $finalDir $targetName
                if (Test-FileLong $target) { continue }
                $rel2 = '/dav' + $srcDir + '/' + $nm
                $url2 = [string]$cfg.alistBase + (($rel2 -split '/' | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/')
                $req2 = [System.Net.HttpWebRequest]::Create($url2)
                $req2.Method = 'GET'
                $req2.Headers.Add('Authorization', "Basic $b64")
                $req2.Timeout = 30000
                $resp2 = $req2.GetResponse()
                $fs2 = New-Object System.IO.FileStream((ConvertTo-LongPath $target), [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
                try { $resp2.GetResponseStream().CopyTo($fs2) } finally { $fs2.Close(); $resp2.Close() }
                Write-CacheLog -Config $cfg -Message ("附带字幕已保存: {0}" -f $targetName)
            }
        } catch {
            Write-CacheLog -Config $cfg -Level 'WARN' -Message ('字幕下载失败: ' + $_.Exception.Message)
        }
    }
    # 写盘前重读墓碑，把被网页取消的条目剔掉。
    # 不做这一步的话：一轮下载结束时整份写回内存里的旧 catalog，会把用户删掉的条目复活。
    function Save-CatalogSafe {
        # 1) 先跟磁盘对齐「用户能改的字段」。
        #    这一轮可能跑了 160 秒，期间用户在网页上暂停/继续/改优先级，必须听磁盘的。
        $diskMap = Read-Catalog -Config $cfg
        foreach ($k in @($diskMap.Keys)) {
            if (-not $catalog.ContainsKey($k)) {
                # 网页上新建的条目，补进来
                $catalog[$k] = $diskMap[$k]
                continue
            }
            $disk = $diskMap[$k]
            $mem = $catalog[$k]
            $origState = $null
            $origPrio = $null
            if ($script:catalogOriginal.ContainsKey($k)) {
                $origState = [string]$script:catalogOriginal[$k].state
                $origPrio = [int]$script:catalogOriginal[$k].priority
            }
            # 只认「暂停」这一种用户动作。
            # 之前是「只要磁盘 state 和快照不同就听磁盘的」，结果两个下载进程互相覆盖：
            # A 写 downloading，B 看到后又写回 pending，页面就会显示「排队中但磁盘在减」。
            if ([string]$disk.state -eq 'paused' -and [string]$mem.state -ne 'done') {
                $mem.state = 'paused'
                $mem.nextAttemptAt = $disk.nextAttemptAt
                $mem.failCount = $disk.failCount
            }
            # 路径可能已被规范化迁移（去掉尾部点号等）或由其它进程更新：本地路径以磁盘为准，
            # 避免本进程启动时的旧快照把已迁移的 localPath 覆盖回不可访问的旧路径。
            if ($disk.PSObject.Properties.Name -contains 'localPath' -and -not [string]::IsNullOrWhiteSpace([string]$disk.localPath) -and [string]$disk.localPath -ne [string]$mem.localPath) {
                $mem.localPath = [string]$disk.localPath
            }
            # 另一个并发下载进程已把该任务收尾：以磁盘的 done 为准，
            # 不能让本进程启动时的旧快照把它覆盖回 downloading。
            if ([string]$disk.state -eq 'done' -and [string]$mem.state -ne 'done') {
                foreach ($prop in @('state', 'completedAt', 'size', 'localPath', 'failCount', 'lastError', 'nextAttemptAt')) {
                    if ($disk.PSObject.Properties.Name -contains $prop) {
                        if ($mem.PSObject.Properties.Name -contains $prop) { $mem.$prop = $disk.$prop }
                        else { $mem | Add-Member -NotePropertyName $prop -NotePropertyValue $disk.$prop }
                    }
                }
            }
            # priority 变了 = 用户改过优先级（片单会自动抬到 10，但用户可能设了 20）
            if ($null -ne $origPrio -and [int]$disk.priority -ne $origPrio) {
                $mem.priority = [int]$disk.priority
            }
        }

        # 2) 墓碑：网页上取消掉的，绝不写回
        $tomb = Read-Tombstones -Config $cfg
        foreach ($k in @($catalog.Keys)) {
            if ($tomb.ContainsKey($k)) {
                $catalog.Remove($k)
                $partGone = $false
                try {
                    $h = [System.BitConverter]::ToString(
                        [System.Security.Cryptography.MD5]::Create().ComputeHash(
                            [Text.Encoding]::UTF8.GetBytes($k))).Replace('-', '').ToLower()
                    $pf = Join-Path (Join-Path $cfg.cacheRoot 'parts') ($h + '.part')
                    if (Test-Path -LiteralPath $pf) { Remove-Item -LiteralPath $pf -Force -ErrorAction Stop; $partGone = $true }
                    Get-ChildItem -LiteralPath (Join-Path $cfg.stateDir 'dl') -Filter "$h.*" -ErrorAction SilentlyContinue |
                        Remove-Item -Force -ErrorAction SilentlyContinue
                } catch { }
                Write-CacheLog -Config $cfg -Message ("已取消的任务不再写回: {0}  半成品清理={1}" -f $k, $partGone)
            }
        }
        Save-Catalog -Config $cfg -Catalog $catalog
    }
    $statePath = Join-Path $cfg.stateDir 'sync-state.json'
    $dlDir = Join-Path $cfg.stateDir 'dl'

    # ------------------------------------------------ 1. 扫描 AList 日志
    $logLen = 0L
    if (Test-Path -LiteralPath $cfg.alistLog) { $logLen = (Get-Item -LiteralPath $cfg.alistLog).Length }

    $scanFrom = -1L
    if (Test-Path -LiteralPath $statePath) {
        try {
            $st = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($st.PSObject.Properties.Name -contains 'logOffset') { $scanFrom = [long]$st.logOffset }
        } catch { $scanFrom = -1L }
    }

    if ($scanFrom -lt 0 -or $scanFrom -gt $logLen) {
        # 首次运行或日志被轮转：从当前位置开始，不回灌历史
        $scanFrom = $logLen
        Write-CacheLog -Config $cfg -Message ("初始化日志偏移: {0}" -f $scanFrom)
    }

    $newEvents = @()
    if ($logLen -gt $scanFrom) {
        $sliceLen = $logLen - $scanFrom
        if ($sliceLen -gt 8MB) {
            $scanFrom = $logLen - 8MB
            $sliceLen = 8MB
        }
        $text = Read-LogSlice -Path $cfg.alistLog -From $scanFrom -To $logLen
        if ($text) {
            $nl = $text.IndexOf("`n")
            if ($nl -ge 0) { $text = $text.Substring($nl + 1) }
            $newEvents = Get-VideoPlayEvents -Config $cfg -Text $text
        }
        $scanFrom = $logLen
    }

    $queuedNow = 0
    # 默认不因为「播放了」就把片子塞进缓存队列 —— 用户的原则是「先缓存，再看」。
    # 边看边下会抢带宽，而且正在看的那部本来就不需要再下一遍。
    # 要恢复旧行为，把 cache-config.json 的 autoQueueOnPlay 设成 true。
    $autoQueueOnPlay = $false
    if ($cfg.PSObject.Properties.Name -contains 'autoQueueOnPlay') { $autoQueueOnPlay = [bool]$cfg.autoQueueOnPlay }
    foreach ($ev in $newEvents) {
        # 从本地缓存挂载播放 = 播放的是本地缓存副本：先等价映射回片源挂载，再去掉
        # 文件名里的 localNameSuffix（【本地】），才能匹配到 catalog 的云端 vpath 刷新 lastPlayed。
        $evPath = Resolve-PlayEventCatalogPath -Config $cfg -VPath $ev.VPath
        $local = Get-CacheLocalPath -Config $cfg -VPath $evPath
        if ($null -eq $local) { continue }

        # 用户主动取消过的，别因为日志里还留着那条播放记录就把它重新入队
        $tombNow = Read-Tombstones -Config $cfg
        if ($tombNow.ContainsKey($evPath)) { continue }

        if (-not $catalog.ContainsKey($evPath)) {
            if (-not $autoQueueOnPlay) {
                # 只更新「最近播放」不建任务；正在看的片子不应同时被下载
                Write-CacheLog -Config $cfg -Message ("检测到播放（不入队，按「先缓存后看」策略）: {0}" -f $evPath)
                continue
            }
            $e = New-CatalogEntry -VPath $evPath -LocalPath $local
            $e.lastPlayed = $ev.Time
            $catalog[$evPath] = $e
            $queuedNow++
            Write-CacheLog -Config $cfg -Message ("检测到播放，入队: {0}" -f $evPath)
        } else {
            $e = $catalog[$evPath]
            $prev = $e.lastPlayed
            if ($null -eq $prev -or [string]$prev -lt $ev.Time) { $e.lastPlayed = $ev.Time }
            if ($e.state -eq 'failed' -and [string]$e.nextAttemptAt -lt (Get-Date).ToString('o')) {
                $e.state = 'pending'
                $e.nextAttemptAt = $null
                Write-CacheLog -Config $cfg -Message ("失败任务重新入队: {0}" -f $evPath)
            }
        }

        # 追剧：开播一集，自动把后面 seriesAhead 集排队
        $ahead = [int]$cfg.seriesAhead
        if ($ahead -gt 0) {
            foreach ($nx in @(Get-SeriesNextEpisodes -Config $cfg -VPath $evPath -Count $ahead)) {
                if ($catalog.ContainsKey($nx)) {
                    if ($catalog[$nx].state -ne 'done') { $catalog[$nx].priority = 0 }
                    continue
                }
                $nlocal = Get-CacheLocalPath -Config $cfg -VPath $nx
                if ($null -eq $nlocal) { continue }
                $catalog[$nx] = New-CatalogEntry -VPath $nx -LocalPath $nlocal -Priority 0 -Source 'series-ahead'
                Write-CacheLog -Config $cfg -Message ("追剧预取入队: {0}" -f $nx)
            }
        }
    }

    # ------------------------------------------------ 2. 手工指定入队
    foreach ($vp in $QueuePath) {
        if ([string]::IsNullOrWhiteSpace($vp)) { continue }
        $vp = $vp.Trim()
        # 手动指定的路径 = 明确要，撤销墓碑
        $tombQ = Read-Tombstones -Config $cfg
        if ($tombQ.ContainsKey($vp)) { $tombQ.Remove($vp); Save-Tombstones -Config $cfg -Map $tombQ }
        $local = Get-CacheLocalPath -Config $cfg -VPath $vp
        if ($null -eq $local) {
            Write-CacheLog -Config $cfg -Level 'WARN' -Message ("路径不在 {0} 下，忽略: {1}" -f $cfg.sourceMount, $vp)
            continue
        }
        if ($catalog.ContainsKey($vp)) {
            $e = $catalog[$vp]
            if ($e.state -ne 'done') { $e.state = 'pending'; $e.nextAttemptAt = $null; $e.failCount = 0 }
        } else {
            $catalog[$vp] = New-CatalogEntry -VPath $vp -LocalPath $local
        }
        $queuedNow++
        Write-CacheLog -Config $cfg -Message ("手工入队: {0}" -f $vp)
    }

    Write-Utf8NoBom -Path $statePath -Text ((@{
        logOffset = $scanFrom
        updatedAt = (Get-Date).ToString('o')
    }) | ConvertTo-Json)

    Save-CatalogSafe

    if ($OnlyQueue) {
        exit 0
    }

    # ------------------------------------------------ 3. 选一个可下载的任务
    $now = Get-Date
    $task = $null
    if (-not [string]::IsNullOrWhiteSpace($TaskPath)) {
        # 编排器指定了具体文件：只用它，不自己挑
        if (-not $catalog.ContainsKey($TaskPath)) { exit 0 }
        $task = $catalog[$TaskPath]
        if ($task.state -eq 'done' -or $task.state -eq 'paused') { exit 0 }
        if ($task.nextAttemptAt -and [string]$task.nextAttemptAt -ne '' -and [datetime]$task.nextAttemptAt -gt $now) { exit 0 }
    } else {
        $candidates = @($catalog.Values | Where-Object {
            ($_.state -eq 'pending' -or $_.state -eq 'downloading' -or $_.state -eq 'failed') -and
            ($null -eq $_.nextAttemptAt -or [string]$_.nextAttemptAt -eq '' -or [datetime]$_.nextAttemptAt -le $now)
        } | Sort-Object -Property @{ Expression = { [int]$_.priority }; Descending = $true },
                                 @{ Expression = { if ($_.lastPlayed) { [datetime]$_.lastPlayed } else { [datetime]'2000-01-01' } }; Descending = $true },
                                 @{ Expression = { if ($_.lastQueued) { [datetime]$_.lastQueued } else { [datetime]'2000-01-01' } }; Descending = $true })
        if ($candidates.Count -eq 0) { exit 0 }
        $task = $candidates[0]
    }

    # ------------------------------------------------ 4. 播放让路
    if (-not $IgnorePlayback) {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $busy = 0
        $probes = 0
        while ($watch.Elapsed.TotalSeconds -lt 4) {
            $clients = @(Get-RemoteWebDavClients -Port 5244)
            if ($clients.Count -eq 0) { break }      # 没人连着，直接开
            $probes++
            if (Test-PlaybackActive -Config $cfg -Port 5244) { $busy++ }
            Start-Sleep -Milliseconds 1500
        }
        if ($probes -gt 0 -and $busy -ge 2) {
            $who = (@(Get-RemoteWebDavClients -Port 5244)) -join ','
            Write-CacheLog -Config $cfg -Message ("检测到远端正在播放（AList 有数据流出），本轮让路。客户端: {0}" -f $who)
            exit 0
        }
    }

    # ------------------------------------------------ 5. 准备目标
    $vpath = $task.vpath
    $finalPath = ConvertTo-SafeLocalPath ([string]$task.localPath)
    if ($finalPath -ne [string]$task.localPath) { $task.localPath = $finalPath }
    $hash = [System.BitConverter]::ToString(
        [System.Security.Cryptography.MD5]::Create().ComputeHash(
            [Text.Encoding]::UTF8.GetBytes($vpath))).Replace('-', '').ToLower()
    # 半成品必须和目标在同一个盘，否则完成时要跨盘整文件复制（几十 GB 会非常慢）。
    # 取「匹配到的最长根路径」，避免 D:\...\content 把 D:\...\content\E盘 也匹配掉。
    $partsDir = Join-Path $cfg.cacheRoot 'parts'
    if ($finalPath) {
        $bestLen = -1
        foreach ($cr in (Get-CacheRoots -Config $cfg)) {
            $crp = [string]$cr.path
            if ($crp -eq '') { continue }
            if (-not $finalPath.StartsWith($crp, [StringComparison]::OrdinalIgnoreCase)) { continue }
            if ($crp.Length -le $bestLen) { continue }
            if ($cr.PSObject.Properties.Name -contains 'partsDir' -and -not [string]::IsNullOrWhiteSpace([string]$cr.partsDir)) {
                $bestLen = $crp.Length
                $partsDir = [string]$cr.partsDir
            }
        }
    }
    if (-not (Test-Path -LiteralPath $partsDir)) { New-Item -ItemType Directory -Path $partsDir -Force | Out-Null }
    $partPath = Join-Path $partsDir ($hash + '.part')
    $finalDir = Split-Path -Parent $finalPath
    # 最终目录不在这里创建：只有真正收尾（块齐/本轮结束）时才建，避免未完成任务留下空目录。

    if (Test-FileLong $finalPath) {
        $task.state = 'done'
        if (-not $task.completedAt) { $task.completedAt = (Get-Date).ToString('o') }
        Save-CatalogSafe
        exit 0
    }

    # AList 没起来就本轮跳过，不要记成失败。
    # 会遇到的场景：刚开机 AList 还没拉起、或 04:00 备份正在停服务。
    try {
        $null = Invoke-RestMethod -Uri ([string]$cfg.alistBase + '/ping') -TimeoutSec 5 -ErrorAction Stop
    } catch {
        Write-CacheLog -Config $cfg -Level 'WARN' -Message 'AList 暂时不可用（未启动或正在备份），本轮跳过'
        $task.nextAttemptAt = (Get-Date).AddMinutes(2).ToString('o')
        Save-CatalogSafe
        exit 0
    }

    # 取远端大小
    # 注意：有些目录（名字里带 "..." 之类）AList 的 WebDAV 解析不了，PROPFIND 会 404。
    # 以前这里没有 try/catch，异常直接把子进程打崩 -> 任务永远停在 pending -> 每 10 秒重试一次死循环。
    # 现在：WebDAV 失败就退回 AList 自己的 /api/fs/get；两条都失败才算真失败（记 lastError + 退避）。
    $cred = Get-Content -LiteralPath (Join-Path $here '..\alist.credentials.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(("{0}:{1}" -f $cred.Username, $cred.Password)))
    $rel = '/dav' + $vpath
    $url = [string]$cfg.alistBase + (($rel -split '/' | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/')
    $useRaw = $false

    # AList API 登录（拿 token 用；失败返回 $null）
    $script:alistToken = $null
    function Get-AlistToken {
        if ($script:alistToken) { return $script:alistToken }
        try {
            $body = @{ username = $cred.Username; password = $cred.Password } | ConvertTo-Json -Compress
            $r = Invoke-RestMethod -Uri ([string]$cfg.alistBase + '/api/auth/login') -Method Post -ContentType 'application/json' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 15 -ErrorAction Stop
            if ($r.code -eq 200 -and $r.data.token) { $script:alistToken = $r.data.token; return $r.data.token }
        } catch { }
        return $null
    }
    # 用 API 取文件信息（size / raw_url）。成功返回对象，失败返回 $null。
    function Get-AlistFileInfo {
        param([string]$VPath)
        $tk = Get-AlistToken
        if (-not $tk) { return $null }
        try {
            $body = @{ path = $VPath; password = '' } | ConvertTo-Json -Compress
            $r = Invoke-RestMethod -Uri ([string]$cfg.alistBase + '/api/fs/get') -Method Post -Headers @{ Authorization = $tk } -ContentType 'application/json' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 30 -ErrorAction Stop
            if ($r.code -eq 200 -and $r.data) { return $r.data }
        } catch { }
        return $null
    }

    $totalSize = [long]$task.size
    if ($totalSize -le 0) {
        $sizeErr = ''
        # 1) WebDAV PROPFIND
        try {
            $req = [System.Net.HttpWebRequest]::Create($url)
            $req.Method = 'PROPFIND'
            $req.Headers.Add('Authorization', "Basic $b64")
            $req.Headers.Add('Depth', '0')
            $req.ContentType = 'application/xml'
            $req.Timeout = 30000
            $bodyXml = '<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:getcontentlength/></d:prop></d:propfind>'
            $bb = [Text.Encoding]::UTF8.GetBytes($bodyXml)
            $req.ContentLength = $bb.Length
            $rs = $req.GetRequestStream(); $rs.Write($bb, 0, $bb.Length); $rs.Close()
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
            $xml = $sr.ReadToEnd(); $sr.Close(); $resp.Close()
            [xml]$doc = $xml
            $node = $doc.SelectSingleNode('//*[local-name()="getcontentlength"]')
            if ($node -and $node.InnerText) { $totalSize = [long]$node.InnerText }
            else { $sizeErr = 'WebDAV 未返回长度' }
        } catch { $sizeErr = 'WebDAV: ' + $_.Exception.Message.Split("`n")[0] }

        # 2) 回退：AList API
        if ($totalSize -le 0) {
            $info = Get-AlistFileInfo -VPath $vpath
            if ($info -and [long]$info.size -gt 0) {
                $totalSize = [long]$info.size
                Write-CacheLog -Config $cfg -Level 'WARN' -Message ("WebDAV 取大小失败，已用 AList API 补上: {0} ({1})" -f (Format-Size $totalSize), $sizeErr)
            } elseif (-not $sizeErr) { $sizeErr = 'AList API 未返回长度' }
            else { $sizeErr += ' / AList API 无结果' }
        }

        if ($totalSize -le 0) {
            $task.state = 'failed'
            $task.lastError = ('取大小失败: ' + $sizeErr)
            $task.failCount = [int]$task.failCount + 1
            $task.nextAttemptAt = (Get-Date).AddMinutes([int]$cfg.backoffMinutes).ToString('o')
            Save-CatalogSafe
            Write-CacheLog -Config $cfg -Level 'ERROR' -Message ("取大小失败（退避 {0} 分钟）: {1} — {2}" -f $cfg.backoffMinutes, $vpath, $sizeErr)
            exit 2
        }
        $task.size = $totalSize
    }
    if ($totalSize -le 0) { exit 2 }

    # WebDAV 可达性探测：这个文件在 WebDAV 里拿不到（404）时，改走 AList 直链（raw_url，支持 Range）。
    try {
        $probe = [System.Net.HttpWebRequest]::Create($url)
        $probe.Method = 'GET'
        $probe.Headers.Add('Authorization', "Basic $b64")
        $probe.AddRange(0, 0)
        $probe.Timeout = 15000
        $probe.AllowAutoRedirect = $false
        $pr = $probe.GetResponse()
        $pc = [int]$pr.StatusCode
        $pr.Close()
        if ($pc -lt 200 -or $pc -ge 300) { throw ('HTTP ' + $pc) }
    } catch {
        $info2 = Get-AlistFileInfo -VPath $vpath
        if ($info2 -and $info2.raw_url) {
            $url = [string]$info2.raw_url
            $useRaw = $true
            Write-CacheLog -Config $cfg -Level 'WARN' -Message ("WebDAV 不可用，改用直链下载: {0}" -f $_.Exception.Message.Split("`n")[0])
        } else {
            Write-CacheLog -Config $cfg -Level 'WARN' -Message ("WebDAV 探测失败且拿不到直链: {0}" -f $_.Exception.Message.Split("`n")[0])
        }
    }

    # 磁盘空间（按「还差多少」算，不是按整文件大小）
    # 之前用 $totalSize 判断，续传时已经有 46 GB 在盘上仍要求 80+5 GB 空闲，
    # 导致大文件下了 57% 就永远卡在"磁盘不足"里再也起不来。
    $drive = (Split-Path -Qualifier $cfg.contentDir).TrimEnd(':')
    $spaceInfo = Get-FreeSpaceInfo -Path ([string]$cfg.contentDir) -Drive $drive
    if ($null -eq $spaceInfo -or [long]$spaceInfo.Total -le 0) {
        Write-CacheLog -Config $cfg -Level 'WARN' -Message ("无法读取磁盘剩余空间，暂停本轮下载: {0}" -f $cfg.contentDir)
        $task.nextAttemptAt = (Get-Date).AddMinutes([int]$cfg.backoffMinutes).ToString('o')
        Save-CatalogSafe
        exit 0
    }
    $free = [long]$spaceInfo.Free
    # 已有进度要从「分块进度文件」里累加——catalog 根本没有 have 字段，
    # 之前读 catalog.have 永远得 0，于是续传时仍按整文件大小要空间，大文件永远起不来。
    $alreadyHave = 0L
    $hash0 = Get-ShortHash $vpath
    $dlDir0 = Join-Path $cfg.stateDir 'dl'
    if (Test-Path -LiteralPath $dlDir0) {
        Get-ChildItem -LiteralPath $dlDir0 -File -Filter ($hash0 + '*') -ErrorAction SilentlyContinue | ForEach-Object {
            try {
                $txt = (Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8).Trim()
                if ($txt -match '^\d+$') { $alreadyHave += [long]$txt }
            } catch { }
        }
    }
    if ($alreadyHave -lt 0) { $alreadyHave = 0 }
    if ($alreadyHave -gt $totalSize) { $alreadyHave = $totalSize }
    $remainBytes = $totalSize - $alreadyHave
    if ($free -lt ($remainBytes + [double]$cfg.minFreeGB * 1GB)) {
        Write-CacheLog -Config $cfg -Level 'WARN' -Message ("磁盘空间不足，暂停下载。还需 {0}，剩余 {1}" -f (Format-Size $remainBytes), (Format-Size $free))
        $task.nextAttemptAt = (Get-Date).AddMinutes([int]$cfg.backoffMinutes).ToString('o')
        Save-CatalogSafe
        exit 0
    }

    # 分块
    $conns = [int]$cfg.maxConcurrentDownloads
    if ($conns -lt 1) { $conns = 1 }
    if ($conns -gt 32) { $conns = 32 }
    $segSize = [long][Math]::Ceiling($totalSize / $conns)
    $blocks = @()
    for ($i = 0; $i -lt $conns; $i++) {
        $s = [long]$i * $segSize
        $e = [Math]::Min($s + $segSize - 1, $totalSize - 1)
        if ($s -gt $e) { break }
        $blocks += [pscustomobject]@{ Index = $i; Start = $s; End = $e; Want = ($e - $s + 1) }
    }

    # 关键：先把 part 标记为「稀疏文件」再定长。
    # test 过：不这样做时，第 3 块一开始写就按它的起始偏移把文件撑到 28GB，白占 28GB 磁盘。
    if (Test-Path -LiteralPath $partPath) {
        if ((Get-Item -LiteralPath $partPath).Length -gt $totalSize) {
            Remove-Item -LiteralPath $partPath -Force
            Get-ChildItem -LiteralPath $dlDir -Filter "$hash.*" -ErrorAction SilentlyContinue | Remove-Item -Force
        }
    }
    $sparseOk = $false
    try { $sparseOk = Enable-SparseFile -Path $partPath } catch { $sparseOk = $false }
    if ($sparseOk) {
        $fx = New-Object System.IO.FileStream($partPath, [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
        try { $fx.SetLength($totalSize) } finally { $fx.Close() }
    } else {
        Write-CacheLog -Config $cfg -Level 'WARN' -Message '该磁盘不支持稀疏文件，下载期间临时占用会偏大'
    }

    $donePaths = @{}
    $doneBytes = 0L
    foreach ($b in $blocks) {
        $dp = Join-Path $dlDir ("{0}.b{1}.done" -f $hash, $b.Index)
        $donePaths[$b.Index] = $dp
        $have = 0L
        if (Test-Path -LiteralPath $dp) {
            try { $have = [long]((Get-Content -LiteralPath $dp -Raw -Encoding UTF8).Trim()) } catch { $have = 0L }
        }
        if ($have -lt 0 -or $have -gt $b.Want) { $have = 0L }
        $doneBytes += $have
    }

    if ($doneBytes -ge $totalSize) {
        # 所有块都齐了
        Ensure-DirectoryLong $finalDir
        if (Test-FileLong $partPath) {
            if ((Get-FileLengthLong $partPath) -ne $totalSize) {
                $fsx = New-Object System.IO.FileStream((ConvertTo-LongPath $partPath), [System.IO.FileMode]::Open,
                    [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
                try { $fsx.SetLength($totalSize) } finally { $fsx.Close() }
            }
        }
        Move-FileLong -Source $partPath -Destination $finalPath -Force
        Save-Sidecars -VPath $vpath -FinalPath $finalPath
        Get-ChildItem -LiteralPath $dlDir -Filter "$hash.*" -ErrorAction SilentlyContinue | Remove-Item -Force
        $task.state = 'done'
        $task.completedAt = (Get-Date).ToString('o')
        $task.failCount = 0
        $task.lastError = $null
        Save-CatalogSafe
        Write-CacheLog -Config $cfg -Message ("缓存完成: {0}" -f $vpath)
        exit 0
    }

    Write-CacheLog -Config $cfg -Message ("开始下载: {0}  已有 {1}/{2}  块数 {3}" -f $vpath, (Format-Size $doneBytes), (Format-Size $totalSize), $blocks.Count)
    $task.state = 'downloading'
    Save-CatalogSafe

    # ------------------------------------------------ 6. 并行下载
    $shared = [hashtable]::Synchronized(@{ Stop = $false })
    # 立刻叫停下所有在飞的请求，避免 EndInvoke 卡住到 ReadWriteTimeout
    $abortAll = {
        $shared.Stop = $true
        foreach ($k in @($shared.Keys)) {
            if ([string]$k -like 'req_*') { try { $shared[$k].Abort() } catch { } }
        }
    }
    $deadline = [DateTime]::UtcNow.AddSeconds($runSec)
    $chunkBytes = [long]$cfg.chunkMB * 1MB
    $enc = [Text.Encoding]::UTF8

    $worker = {
        param($url, $auth, $blockStart, $blockEnd, $partPath, $donePath, $have, $chunkBytes, $deadlineTicks, $shared, $rateBytesPerSec)

        $ErrorActionPreference = 'Stop'
        $deadline = [DateTime]::UtcNow.AddTicks($deadlineTicks)
        $startedAt = [DateTime]::UtcNow
        $enc = New-Object System.Text.UTF8Encoding($false)
        $reqKey = 'req_' + [string]$blockStart

        function Save-Done([string]$path, [long]$n, $encObj) {
            try { [System.IO.File]::WriteAllText($path, [string]$n, $encObj) } catch { }
        }

        $fs = $null
        $pos = $blockStart + $have
        $buf = New-Object byte[] 262144
        $lastReport = [DateTime]::UtcNow
        try {
            $fs = New-Object System.IO.FileStream($partPath, [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)

            while ($pos -le $blockEnd) {
                if ($shared.Stop) { break }
                if ([DateTime]::UtcNow -ge $deadline) { break }

                $chunkEnd = [Math]::Min($pos + $chunkBytes - 1, $blockEnd)
                $want = [long]($chunkEnd - $pos + 1)
                $got = 0L
                $attempt = 0
                while ($attempt -lt 3) {
                    $attempt++
                    $req = $null
                    $resp = $null
                    $st = $null
                    try {
                        $req = [System.Net.HttpWebRequest]::Create($url)
                        $req.Method = 'GET'
                        if ($auth) { $req.Headers.Add('Authorization', $auth) }
                        $req.AddRange($pos, $chunkEnd)
                        $req.Timeout = 20000
                        $req.ReadWriteTimeout = 15000
                        $req.AllowAutoRedirect = $false
                        $shared[$reqKey] = $req
                        $resp = $req.GetResponse()
                        $code = [int]$resp.StatusCode
                        if ($code -ne 206) { throw ("expect 206, got {0}" -f $code) }
                        $st = $resp.GetResponseStream()
                        $fs.Seek($pos, [System.IO.SeekOrigin]::Begin) | Out-Null
                        $got = 0L
                        while ($got -lt $want) {
                            if ($shared.Stop) { break }
                            if ([DateTime]::UtcNow -ge $deadline) { break }
                            $n = $st.Read($buf, 0, $buf.Length)
                            if ($n -le 0) { break }
                            $fs.Write($buf, 0, $n)
                            $got += $n
                            # 限速：把这个连接已经「超发」的字节数换成睡眠
                            if ($rateBytesPerSec -gt 0) {
                                $el2 = ([DateTime]::UtcNow - $startedAt).TotalSeconds
                                $over = ($pos - $blockStart + $got) - ($rateBytesPerSec * $el2)
                                if ($over -gt 0) {
                                    $ms = [int][Math]::Min(1500, ($over / $rateBytesPerSec) * 1000)
                                    if ($ms -gt 0) { Start-Sleep -Milliseconds $ms }
                                }
                            }
                            $nowT = [DateTime]::UtcNow
                            if (($nowT - $lastReport).TotalMilliseconds -ge 1000) {
                                try { $fs.Flush() } catch { }
                                Save-Done $donePath ($pos - $blockStart + $got) $enc
                                $lastReport = $nowT
                            }
                        }
                        break
                    } catch {
                        if ($attempt -ge 3) { break }
                        Start-Sleep -Seconds 2
                    } finally {
                        if ($st) { try { $st.Close() } catch { } }
                        if ($resp) { try { $resp.Close() } catch { } }
                        try { if ($shared.ContainsKey($reqKey)) { $shared.Remove($reqKey) } } catch { }
                    }
                }
                if ($got -le 0) { break }
                $pos += $got
                Save-Done $donePath ($pos - $blockStart) $enc
                if ($got -lt $want) { break }
            }
        } finally {
            try { if ($fs) { $fs.Flush() } } catch { }
            try { if ($fs) { $fs.Close() } } catch { }
            Save-Done $donePath ($pos - $blockStart) $enc
        }
        return $pos - $blockStart
    }

    # 限速：maxTotalMbps 均摊到每条连接
    $totalMbps = 0
    if ($MaxMbps -gt 0) { $totalMbps = $MaxMbps }
    elseif ($cfg.PSObject.Properties.Name -contains 'maxTotalMbps') { $totalMbps = [int]$cfg.maxTotalMbps }
    $rateBytesPerSec = 0.0
    if ($totalMbps -gt 0 -and $blocks.Count -gt 0) {
        $rateBytesPerSec = ($totalMbps * 1000000.0 / 8.0) / $blocks.Count
        Write-CacheLog -Config $cfg -Message ("限速生效: 总 {0} Mbps, 每连接 {1:N2} MB/s" -f $totalMbps, ($rateBytesPerSec / 1MB))
    }

    $jobs = @()
    foreach ($b in $blocks) {
        $have = 0L
        $dp = $donePaths[$b.Index]
        try { $have = [long]((Get-Content -LiteralPath $dp -Raw -Encoding UTF8).Trim()) } catch { $have = 0L }
        if ($have -ge $b.Want) { continue }
        $ps = [powershell]::Create()
        [void]$ps.AddScript($worker).
            AddArgument($url).AddArgument($(if ($useRaw) { '' } else { 'Basic ' + $b64 })).
            AddArgument([long]$b.Start).AddArgument([long]$b.End).
            AddArgument($partPath).AddArgument($dp).AddArgument([long]$have).
            AddArgument([long]$chunkBytes).AddArgument([long]($deadline - [DateTime]::UtcNow).Ticks).
            AddArgument($shared).AddArgument([double]$rateBytesPerSec)
        $jobs += [pscustomobject]@{ Block = $b; PS = $ps; H = $ps.BeginInvoke() }
    }

    # ------------------------------------------------ 7. 监控（速度 + 播放让路）
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $lastBytes = $doneBytes
    $lastT = 0.0
    $dlLogOffset = 0L
    try { $dlLogOffset = (Get-Item -LiteralPath $cfg.alistLog).Length } catch { }
    $userStopped = $false
    $lastChk = 0.0
    while ($true) {
        $running = @($jobs | Where-Object { -not $_.H.IsCompleted })
        $nowBytes = 0L
        foreach ($b in $blocks) {
            $dp = $donePaths[$b.Index]
            try { $nowBytes += [long]((Get-Content -LiteralPath $dp -Raw -Encoding UTF8).Trim()) } catch { }
        }
        $el = $sw.Elapsed.TotalSeconds
        # 用户可能随时在网页上暂停或取消：每 2 秒核对一次，不能让进程傻跑到文件完成
        if ($el - $lastChk -ge 2) {
            $lastChk = $el
            $diskTask = $null
            try {
                $diskCat = Read-Catalog -Config $cfg
                if ($diskCat.ContainsKey($vpath)) { $diskTask = $diskCat[$vpath] }
            } catch { }
            if ($null -eq $diskTask) {
                Write-CacheLog -Config $cfg -Message ("任务已被移除，中止本轮: {0}" -f $vpath)
                $userStopped = $true
                & $abortAll
                break
            }
            if ([string]$diskTask.state -eq 'paused') {
                Write-CacheLog -Config $cfg -Message ("用户暂停，中止本轮: {0}" -f $vpath)
                $userStopped = $true
                & $abortAll
                break
            }
        }
        if ($el - $lastT -ge 5) {
            $rate = ($nowBytes - $lastBytes) / ($el - $lastT)
            Write-CacheLog -Config $cfg -Message ("进度 {0}/{1}  {2}/s" -f (Format-Size $nowBytes), (Format-Size $totalSize), (Format-Size $rate))

            # 速度太低，早退（用户手动「立即下载」时不打断）
            if ($el -ge 20 -and -not $Force) {
                $avg = $nowBytes / $el
                if (($avg * 8 / 1MB) -lt [double]$cfg.minSpeedMbps) {
                    Write-CacheLog -Config $cfg -Level 'WARN' -Message ("平均 {0:N1} Mbps 低于阈值 {1} Mbps，中止本轮" -f ($avg * 8 / 1MB), $cfg.minSpeedMbps)
                    & $abortAll
                    break
                }
            }
            $lastBytes = $nowBytes
            $lastT = $el
        }
        if (-not $IgnorePlayback) {
            $curLen = 0L
            try { $curLen = (Get-Item -LiteralPath $cfg.alistLog).Length } catch { }
            if ($curLen -gt $dlLogOffset) {
                $slice = Read-LogSlice -Path $cfg.alistLog -From $dlLogOffset -To $curLen
                if ($slice) {
                    $nl = $slice.IndexOf("`n")
                    if ($nl -ge 0) { $slice = $slice.Substring($nl + 1) }
                    $evs = @(Get-VideoPlayEvents -Config $cfg -Text $slice)
                    if ($evs.Count -gt 0) {
                        Write-CacheLog -Config $cfg -Message ("下载中出现新的播放请求（{0}），让路并结束本轮" -f $evs[0].Client)
                        & $abortAll
                        break
                    }
                }
                $dlLogOffset = $curLen
            }
        }
        if ($running.Count -eq 0) { break }
        if ($sw.Elapsed.TotalSeconds -gt ($runSec + 30)) { & $abortAll }
        Start-Sleep -Seconds 1
    }
    $sw.Stop()

    foreach ($j in $jobs) {
        try { $null = $j.PS.EndInvoke($j.H) } catch { }
        try { $j.PS.Dispose() } catch { }
    }

    # ------------------------------------------------ 8. 结果
    $finalBytes = 0L
    foreach ($b in $blocks) {
        $dp = $donePaths[$b.Index]
        try { $finalBytes += [long]((Get-Content -LiteralPath $dp -Raw -Encoding UTF8).Trim()) } catch { }
    }
    $speedMbps = 0.0
    if ($sw.Elapsed.TotalSeconds -gt 0) {
        $speedMbps = (($finalBytes - $doneBytes) * 8 / 1MB) / $sw.Elapsed.TotalSeconds
    }

    if ($finalBytes -ge $totalSize) {
        Ensure-DirectoryLong $finalDir
        if (Test-FileLong $partPath) {
            if ((Get-FileLengthLong $partPath) -ne $totalSize) {
                $fsx = New-Object System.IO.FileStream((ConvertTo-LongPath $partPath), [System.IO.FileMode]::Open,
                    [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
                try { $fsx.SetLength($totalSize) } finally { $fsx.Close() }
            }
        }
        Move-FileLong -Source $partPath -Destination $finalPath -Force
        Save-Sidecars -VPath $vpath -FinalPath $finalPath
        Get-ChildItem -LiteralPath $dlDir -Filter "$hash.*" -ErrorAction SilentlyContinue | Remove-Item -Force
        $task.state = 'done'
        $task.completedAt = (Get-Date).ToString('o')
        $task.failCount = 0
        $task.lastError = $null
        Write-CacheLog -Config $cfg -Message ("缓存完成: {0}  用时本轮 {1:N0}s  均速 {2:N1} Mbps" -f $vpath, $sw.Elapsed.TotalSeconds, $speedMbps)
    } elseif ($userStopped) {
        # 用户主动暂停/取消：不写低速退避，状态以磁盘为准（Save-CatalogSafe 只认磁盘的 paused，
        # 取消则由墓碑剔除，不会复活）
        Write-CacheLog -Config $cfg -Message ("本轮因用户暂停/取消中止 {0}/{1}" -f (Format-Size $finalBytes), (Format-Size $totalSize))
    } else {
        $task.state = 'downloading'
        if ($speedMbps -lt [double]$cfg.minSpeedMbps -and -not $Force) {
            $task.failCount = [int]$task.failCount + 1
            $task.nextAttemptAt = (Get-Date).AddMinutes([int]$cfg.backoffMinutes).ToString('o')
            $task.lastError = ('速度过低 {0:N1} Mbps' -f $speedMbps)
            Write-CacheLog -Config $cfg -Level 'WARN' -Message ("速度过低，{0} 分钟后再试: {1}" -f $cfg.backoffMinutes, $vpath)
        } else {
            $task.failCount = 0
            $task.nextAttemptAt = $null
            $task.lastError = $null
            Write-CacheLog -Config $cfg -Message ("本轮结束 {0}/{1}  均速 {2:N1} Mbps" -f (Format-Size $finalBytes), (Format-Size $totalSize), $speedMbps)
        }
    }
    Save-CatalogSafe
}
catch {
    $errMsg = [string]$_.Exception.Message
    $errLine = ''
    try { if ($_.InvocationInfo -and $_.InvocationInfo.ScriptLineNumber) { $errLine = ' 行' + $_.InvocationInfo.ScriptLineNumber } } catch { }
    try { Write-CacheLog -Config $cfg -Level 'ERROR' -Message ('本轮异常{0}: {1}' -f $errLine, $errMsg) } catch { }
    try {
        if ($null -ne $task -and ([string]$task.state -ne 'done') -and ([string]$task.state -ne 'paused')) {
            $task.state = 'failed'
            $task.failCount = [int]$task.failCount + 1
            $task.nextAttemptAt = (Get-Date).AddMinutes([int]$cfg.backoffMinutes).ToString('o')
            $task.lastError = $errMsg
            if (Get-Command Save-CatalogSafe -CommandType Function -ErrorAction SilentlyContinue) { Save-CatalogSafe }
            elseif ($null -ne $catalog) { Save-Catalog -Config $cfg -Catalog $catalog }
        }
    } catch { }
    exit 1
}
finally {
    Exit-CacheLock -Handle $lock
}
