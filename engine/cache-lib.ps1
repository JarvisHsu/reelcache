# 影片缓存子系统 —— 公共库
# 被 cache-sync.ps1 / cache-cleanup.ps1 / cache-status.ps1 点源引用
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:CacheLibRoot = $PSScriptRoot
if ([string]::IsNullOrEmpty($script:CacheLibRoot)) {
    $script:CacheLibRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
}

function Get-CacheConfig {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { $Path = Join-Path $script:CacheLibRoot 'cache-config.json' }
    return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Text, $enc)
}

function Write-CacheLog {
    param($Config, [string]$Message, [string]$Level = 'INFO', [switch]$NoFile)
    $line = ('{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message)
    # -NoFile：只打到控制台，不建目录、不写 state/cache.log（cache-cleanup -DryRun 用）
    if ($NoFile) { Write-Host $line; return }
    $line = $line + [Environment]::NewLine
    $p = Join-Path $Config.stateDir 'cache.log'
    $dir = Split-Path -Parent $p
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if ((Test-Path -LiteralPath $p) -and ((Get-Item -LiteralPath $p).Length -gt 4MB)) {
        $old = "$p.1"
        if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue }
        Move-Item -LiteralPath $p -Destination $old -Force -ErrorAction SilentlyContinue
    }
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::AppendAllText($p, $line, $enc)
}

function Initialize-CacheDirs {
    param($Config)
    foreach ($d in @($Config.cacheRoot, $Config.contentDir, $Config.stateDir,
                     (Join-Path $Config.stateDir 'dl'),
                     (Join-Path $Config.cacheRoot 'parts'))) {
        if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    }
}

function ConvertTo-CacheRelPath {
    param($Config, [string]$VPath)
    if ([string]::IsNullOrEmpty($VPath)) { return $null }
    foreach ($m in @($Config.sourceMount, $Config.cacheMount)) {
        if ($VPath -eq $m) { return '' }
        if ($VPath.StartsWith($m + '/')) { return $VPath.Substring($m.Length + 1) }
    }
    return $null
}

function Get-CacheRoots {
    param($Config)
    if ($Config.PSObject.Properties.Name -contains 'contentRoots' -and @($Config.contentRoots).Count -gt 0) {
        return @($Config.contentRoots)
    }
    return @([pscustomobject]@{ path = [string]$Config.contentDir; drive = ''; label = 'default' })
}

function Get-FreeSpaceInfo {
    # 取某个真实路径/盘符的剩余空间。优先 .NET DriveInfo；失败再回退 Get-PSDrive。
    # 服务账户（LocalService）对盘根没权限时，直接 Get-PSDrive 可能返回 0/抛错，不能当成“磁盘已满”。
    param([string]$Path = '', [string]$Drive = '')
    $probes = @()
    if ($Path -ne '') { $probes += $Path }
    $d = $Drive.TrimEnd(':')
    if ($d -ne '') { $probes += ($d + ':\') }
    elseif ($Path -ne '') { try { $probes += (Split-Path -Qualifier $Path) } catch { } }
    foreach ($p in $probes) {
        try {
            $root = [System.IO.Path]::GetPathRoot($p)
            if ($root) {
                $di = New-Object System.IO.DriveInfo($root)
                if ($di.IsReady -and $di.TotalSize -gt 0) {
                    return [pscustomobject]@{ Free = [long]$di.AvailableFreeSpace; Total = [long]$di.TotalSize; Source = $p }
                }
            }
        } catch { }
    }
    foreach ($p in $probes) {
        try {
            $pd = Get-PSDrive -Name (Split-Path -Qualifier $p).TrimEnd(':') -ErrorAction Stop
            if ($pd -and (($pd.Used + $pd.Free) -gt 0)) {
                return [pscustomobject]@{ Free = [long]$pd.Free; Total = [long]($pd.Used + $pd.Free); Source = ('PSDrive:' + $p) }
            }
        } catch { }
    }
    return $null
}

function Select-CacheRoot {
    param($Config, [long]$NeedBytes = 0)
    # 按「可用占比」选，而不是绝对值：
    #   用绝对值会导致大容量盘永远胜出（E 765 GB vs D 258 GB 时 D 永远轮不到），
    #   按占比两盘会同步消耗，长期保持相近的剩余比例。
    $best = $null
    $bestRatio = -1.0
    foreach ($r in (Get-CacheRoots -Config $Config)) {
        $free = 0.0
        $total = 0.0
        $drv = [string]$r.drive
        if ($drv -eq '') { $drv = (Split-Path -Qualifier ([string]$r.path)).TrimEnd(':') }
        $info = Get-FreeSpaceInfo -Path ([string]$r.path) -Drive $drv
        if ($null -ne $info) { $free = [double]$info.Free; $total = [double]$info.Total }
        $ratio = 0.0
        if ($total -gt 0) { $ratio = $free / $total }
        if ($ratio -gt $bestRatio) { $bestRatio = $ratio; $best = $r }
    }
    if ($null -eq $best) { return [string]$Config.contentDir }
    return [string]$best.path
}
# 将单个路径段清洗成 Windows 可安全访问的名字。
# 重点：去掉末尾空格和点——带尾点的目录（如 "AUDIO LIST ... P..."）虽可用 \\?\ 创建，
# 但 AList(Go)/资源管理器/Win32 普通 API 会静默去掉尾点，导致目录打不开。
function ConvertTo-WinSafeSegment {
    param([string]$Segment)
    if ($null -eq $Segment) { return '_' }
    $s = [string]$Segment
    $s = [regex]::Replace($s, '[<>:"/\\|\?\*\x00-\x1F]', '_')
    $s = $s.TrimEnd(' ', '.')
    if ($s -eq '' -or $s -eq '.' -or $s -eq '..') { return '_' }
    $base = ($s -split '\.')[0]
    if ($base -match '^(?i)(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$') { return ('_' + $s) }
    return $s
}

# 清洗整条本地路径的每个路径段（保留盘符/UNC 根不变）。
function ConvertTo-SafeLocalPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
    $root = [System.IO.Path]::GetPathRoot($Path)
    if ([string]::IsNullOrEmpty($root)) { return $Path }
    $rest = $Path.Substring($root.Length)
    $segs = @($rest -split '[\\/]+' | Where-Object { $_ -ne '' } | ForEach-Object { ConvertTo-WinSafeSegment $_ })
    if ($segs.Count -eq 0) { return $Path }
    return ($root.TrimEnd('\') + '\' + ($segs -join '\'))
}

function Get-CacheLocalPath {
    param($Config, [string]$VPath)
    $rel = ConvertTo-CacheRelPath -Config $Config -VPath $VPath
    if ($null -eq $rel -or $rel -eq '') { return $null }
    $root = Select-CacheRoot -Config $Config
    $segs = @()
    foreach ($seg in ($rel -split '/')) {
        if ($seg -eq '') { continue }
        $segs += (ConvertTo-WinSafeSegment $seg)
    }
    if ($segs.Count -eq 0) { return $null }
    $full = Join-Path $root ($segs -join '\')
    # 给本地副本加后缀，否则电视上云端版和本地版同名，分不清在放哪个源
    $suffix = ' 【本地】'
    if ($Config.PSObject.Properties.Name -contains 'localNameSuffix') { $suffix = [string]$Config.localNameSuffix }
    if ($suffix -ne '') {
        $dir = Split-Path -Parent $full
        $name = [System.IO.Path]::GetFileNameWithoutExtension($full)
        $ext = [System.IO.Path]::GetExtension($full)
        $full = Join-Path $dir (ConvertTo-WinSafeSegment ($name + $suffix + $ext))
    }
    return $full
}

# 把 AList 访问日志里的播放事件路径（已去掉 /dav 前缀，如 /★本地缓存★/... 或 /quark/...）
# 归一化成 catalog 的 vpath：
#   1. 从本地缓存挂载播放的，等价映射回片源挂载（cacheMount → sourceMount）；
#   2. 本地缓存副本文件名带 localNameSuffix（如【本地】），去掉后缀才能对上云端 vpath。
# 只做第 1 步时，从 /★本地缓存★ 播放的路径永远匹配不到 catalog（key 不带后缀），
# 会被当「未缓存的播放」忽略，lastPlayed 不刷新。
function Resolve-PlayEventCatalogPath {
    param($Config, [string]$VPath)
    $p = $VPath
    if ([string]::IsNullOrEmpty($p)) { return $p }
    $cm = [string]$Config.cacheMount
    $sm = [string]$Config.sourceMount
    if ($cm -ne '' -and $sm -ne '' -and $p.StartsWith($cm + '/')) {
        $p = $sm + '/' + $p.Substring($cm.Length + 1)
    }
    $suffix = ' 【本地】'
    if ($Config.PSObject.Properties.Name -contains 'localNameSuffix') { $suffix = [string]$Config.localNameSuffix }
    if ($suffix -ne '') {
        $slash = $p.LastIndexOf('/')
        $dir = ''
        $name = $p
        if ($slash -ge 0) { $dir = $p.Substring(0, $slash + 1); $name = $p.Substring($slash + 1) }
        $ext = [System.IO.Path]::GetExtension($name)
        $base = [System.IO.Path]::GetFileNameWithoutExtension($name)
        if ($base.EndsWith($suffix)) {
            $base = $base.Substring(0, $base.Length - $suffix.Length)
            $p = $dir + $base + $ext
        }
    }
    return $p
}

# 迁移已有 catalog 条目的 unsafe localPath（例如历史下载留下的尾部点号目录）：
# 旧路径存在而新路径不存在时，用 \\?\ 把第一个不同的路径段（目录或文件）原地重命名，并更新条目。
function Repair-CatalogLocalPaths {
    param($Config, [hashtable]$Catalog, [switch]$DryRun)
    $changed = 0
    foreach ($k in @($Catalog.Keys)) {
        $e = $Catalog[$k]
        $old = [string]$e.localPath
        if ([string]::IsNullOrWhiteSpace($old)) { continue }
        $new = ConvertTo-SafeLocalPath $old
        if ($new -eq $old) { continue }
        $oldExists = Test-FileLong $old
        $newExists = Test-FileLong $new
        if ($DryRun) {
            # 只读预览：只报告将要迁移的路径，不改盘、不改内存 catalog、不写日志
            if ($oldExists -and -not $newExists) {
                Write-Host ("[DryRun] 将规范化缓存路径: {0} -> {1}" -f $old, $new)
                $changed++
            }
            continue
        }
        $ok = $false
        if ($oldExists -and -not $newExists) {
            $oRoot = [System.IO.Path]::GetPathRoot($old)
            $nRoot = [System.IO.Path]::GetPathRoot($new)
            $oSegs = @($old.Substring($oRoot.Length) -split '[\\/]+' | Where-Object { $_ -ne '' })
            $nSegs = @($new.Substring($nRoot.Length) -split '[\\/]+' | Where-Object { $_ -ne '' })
            $i = 0
            while ($i -lt $oSegs.Count -and $i -lt $nSegs.Count -and $oSegs[$i] -ceq $nSegs[$i]) { $i++ }
            if ($i -lt $oSegs.Count -and $i -lt $nSegs.Count) {
                $oldPrefix = $oRoot.TrimEnd('\') + '\' + (($oSegs[0..$i]) -join '\')
                $newPrefix = $nRoot.TrimEnd('\') + '\' + (($nSegs[0..$i]) -join '\')
                try {
                    Ensure-DirectoryLong (Split-Path -Parent $newPrefix)
                    if ([System.IO.Directory]::Exists((ConvertTo-LongPath $oldPrefix))) {
                        [System.IO.Directory]::Move((ConvertTo-LongPath $oldPrefix), (ConvertTo-LongPath $newPrefix))
                        $ok = $true
                    } elseif ([System.IO.File]::Exists((ConvertTo-LongPath $oldPrefix))) {
                        Move-FileLong -Source $oldPrefix -Destination $newPrefix
                        $ok = $true
                    }
                } catch {
                    try { Write-CacheLog -Config $Config -Level 'WARN' -Message ("缓存路径迁移失败（保留旧路径）: {0} -> {1} :: {2}" -f $old, $new, $_.Exception.Message) } catch { }
                }
            }
        } elseif ($newExists) {
            $ok = $true
        } else {
            # 旧文件还没下载/已不存在：直接改用安全路径，后续下载会落到安全位置
            $ok = $true
        }
        if ($ok) {
            $e.localPath = $new
            $changed++
            try { Write-CacheLog -Config $Config -Message ("缓存路径规范化: {0} -> {1}" -f $old, $new) } catch { }
        }
    }
    return $changed
}

# 反解：把本地文件名里的后缀去掉，映射回 /media 的原名
function Remove-CacheLocalSuffix {
    param($Config, [string]$VPath)
    $suffix = ' 【本地】'
    if ($Config.PSObject.Properties.Name -contains 'localNameSuffix') { $suffix = [string]$Config.localNameSuffix }
    if ($suffix -eq '') { return $VPath }
    $dir = [System.IO.Path]::GetDirectoryName($VPath)
    $name = [System.IO.Path]::GetFileNameWithoutExtension($VPath)
    $ext = [System.IO.Path]::GetExtension($VPath)
    if ($name.EndsWith($suffix)) { $name = $name.Substring(0, $name.Length - $suffix.Length) }
    $d = ($dir -replace '\\', '/')
    return ($d + '/' + $name + $ext)
}

# 与 examples/cache-config.example.json 的 videoExtensions 一致。
# 配置缺这个键（旧版本升级上来的配置 / 按文档手写的最小配置）时回退默认列表，
# 不能返回空数组——否则所有文件都被判成「不是视频」，任务入不了队也清理不到。
$script:DefaultVideoExtensions = @('.mkv', '.mp4', '.ts', '.m2ts', '.avi', '.mov', '.wmv', '.flv', '.rmvb', '.iso', '.mpg', '.mpeg')

function Get-VideoExtensions {
    param($Config)
    if ($null -ne $Config -and ($Config.PSObject.Properties.Name -contains 'videoExtensions')) {
        $exts = @($Config.videoExtensions | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ([string]$_).ToLower() })
        if ($exts.Count -gt 0) { return $exts }
    }
    return $script:DefaultVideoExtensions
}

function Test-IsVideoPath {
    param($Config, [string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $false }
    $ext = [System.IO.Path]::GetExtension($Path)
    if ([string]::IsNullOrEmpty($ext)) { return $false }
    return ((Get-VideoExtensions -Config $Config) -contains $ext.ToLower())
}

# ---------------------------------------------------------------- 目录（catalog）

function Get-CatalogPath { param($Config) Join-Path $Config.stateDir 'catalog.json' }

function Read-Catalog {
    param($Config)
    $p = Get-CatalogPath -Config $Config
    $map = @{}
    if (Test-Path -LiteralPath $p) {
        $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            try {
                $obj = $raw | ConvertFrom-Json
                if ($obj -and ($obj.PSObject.Properties.Name -contains 'files')) {
                    foreach ($pr in $obj.files.PSObject.Properties) {
                        $entry = $pr.Value
                        # 老条目没有 priority/source，补上，避免 StrictMode 下取值报错
                        if (-not ($entry.PSObject.Properties.Name -contains 'priority')) {
                            $entry | Add-Member -NotePropertyName priority -NotePropertyValue 0 -Force
                        }
                        if (-not ($entry.PSObject.Properties.Name -contains 'source')) {
                            $entry | Add-Member -NotePropertyName source -NotePropertyValue 'play' -Force
                        }
                        $map[$pr.Name] = $entry
                    }
                }
            } catch { }
        }
    }
    return $map
}

function Save-Catalog {
    param($Config, [hashtable]$Catalog)
    $p = Get-CatalogPath -Config $Config
    $json = ([ordered]@{ files = $Catalog }) | ConvertTo-Json -Depth 10
    # 允许多部片子并发下载（每个 sync 子进程各自写 catalog）：临时文件名必须唯一，
    # 并用命名互斥锁把「写临时文件 + 原子替换」串行化。以前固定用 catalog.json.tmp + Move-Item -Force，
    # 两个进程同时收尾时会互相踩踏报「当文件已存在时，无法创建该文件」，甚至丢失写入。
    $tmp = ('{0}.{1}.{2}.tmp' -f $p, $PID, [guid]::NewGuid().ToString('N').Substring(0, 8))
    Write-Utf8NoBom -Path $tmp -Text $json
    $mtx = $null
    $locked = $false
    try {
        try {
            $mtx = New-Object System.Threading.Mutex($false, 'Local\ReelcacheCatalogWrite')
            $locked = $mtx.WaitOne(20000)
        } catch { $locked = $false }
        $ok = $false
        for ($i = 0; $i -lt 6; $i++) {
            try {
                if ([System.IO.File]::Exists($p)) { [System.IO.File]::Replace($tmp, $p, [System.Management.Automation.Language.NullString]::Value) }
                else { [System.IO.File]::Move($tmp, $p) }
                $ok = $true
                break
            } catch {
                if ($i -ge 5) { throw }
                Start-Sleep -Milliseconds 150
            }
        }
        if (-not $ok) { throw ('保存 catalog 失败: ' + $p) }
    } finally {
        if ($locked -and $mtx) { try { $mtx.ReleaseMutex() } catch { } }
        if ($mtx) { try { $mtx.Dispose() } catch { } }
        try { if ([System.IO.File]::Exists($tmp)) { [System.IO.File]::Delete($tmp) } } catch { }
    }
}

function New-CatalogEntry {
    param([string]$VPath, [string]$LocalPath, [int]$Priority = 0, [string]$Source = 'play')
    return [pscustomobject]@{
        vpath         = $VPath
        localPath     = $LocalPath
        size          = 0
        state         = 'pending'
        lastPlayed    = $null
        lastQueued    = (Get-Date).ToString('o')
        completedAt   = $null
        nextAttemptAt = $null
        failCount     = 0
        lastError     = $null
        priority      = $Priority
        source        = $Source
    }
}

# ---------------------------------------------------------------- 单实例锁

function Enter-CacheLock {
    param($Config)
    $p = Join-Path $Config.stateDir 'cache.lock'
    $dir = Split-Path -Parent $p
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    try {
        $fs = New-Object System.IO.FileStream($p, [System.IO.FileMode]::OpenOrCreate,
            [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        return $fs
    } catch { return $null }
}

function Exit-CacheLock {
    param($Handle)
    if ($null -ne $Handle) { try { $Handle.Close(); $Handle.Dispose() } catch { } }
}

# 按名字取锁。用于「同时下 N 部」：每个文件一把独立锁，互不阻塞。
function Enter-NamedLock {
    param($Config, [string]$Name)
    $p = Join-Path $Config.stateDir ('lock-{0}.lck' -f $Name)
    $dir = Split-Path -Parent $p
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    try {
        return New-Object System.IO.FileStream($p, [System.IO.FileMode]::OpenOrCreate,
            [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    } catch { return $null }
}

function Get-ShortHash([string]$Text) {
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $h = [System.BitConverter]::ToString($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))).Replace('-', '').ToLower()
    return $h.Substring(0, 12)
}

# ---------------------------------------------------------------- 播放检测

# AList 进程当前的 IO 读取速率（MB/s）。拿不到返回 -1。
# 用来区分「电视在真播放」和「电视只是挂着一个空闲的长连接」。
function Get-AlistIoReadMBps {
    param([string]$ProcessName = 'alist')
    try {
        $o = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfProc_Process -Filter ("Name='{0}'" -f $ProcessName) -ErrorAction Stop
        if ($null -ne $o) { return [double]$o.IOReadBytesPersec / 1MB }
    } catch { }
    return -1.0
}

# 是否正在播放：有远端 WebDAV 客户端 **且** AList 确实在往外吐数据。
# 只有连接但没有数据流动（播放器挂着空闲连接）不算播放。
function Test-PlaybackActive {
    param($Config, [int]$Port = 5244)
    $clients = @(Get-RemoteWebDavClients -Port $Port)
    if ($clients.Count -eq 0) { return $false }
    $io = Get-AlistIoReadMBps
    if ($io -ge 0) { return ($io -ge 1.0) }
    return $true
}

function Get-RemoteWebDavClients {
    param([int]$Port = 5244)
    $out = @()
    try {
        $conns = Get-NetTCPConnection -LocalPort $Port -State Established -ErrorAction Stop
    } catch { return $out }
    foreach ($c in $conns) {
        $ra = [string]$c.RemoteAddress
        if ($ra -eq '127.0.0.1' -or $ra -eq '::1' -or $ra -eq '0.0.0.0' -or $ra -eq '::') { continue }
        if ($out -notcontains $ra) { $out += $ra }
    }
    return $out
}

# ---------------------------------------------------------------- 日志切片

function Read-LogSlice {
    param([string]$Path, [long]$From, [long]$To)
    if ($To -le $From) { return '' }
    $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $len = [int]($To - $From)
        $fs.Seek($From, [System.IO.SeekOrigin]::Begin) | Out-Null
        $buf = New-Object byte[] $len
        $read = 0
        while ($read -lt $len) {
            $n = $fs.Read($buf, $read, $len - $read)
            if ($n -le 0) { break }
            $read += $n
        }
        return [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
    } finally { $fs.Close() }
}

function Get-VideoPlayEvents {
    param($Config, [string]$Text)
    $events = @()
    if ([string]::IsNullOrEmpty($Text)) { return $events }
    $rx = [regex]'\[GIN\]\s+(\d{4})/(\d{2})/(\d{2})\s+-\s+(\d{2}:\d{2}:\d{2})\s*\|\s*(\d{3})\s*\|\s*([^|]*)\|\s*([^|]*)\|\s*([A-Z]+)\s+"([^"]+)"'
    foreach ($m in $rx.Matches($Text)) {
        if ($m.Groups[8].Value -ne 'GET') { continue }
        $client = $m.Groups[7].Value.Trim()
        if ($client -eq '127.0.0.1' -or $client -eq '::1') { continue }
        $path = $m.Groups[9].Value
        if (-not $path.StartsWith('/dav/')) { continue }
        $vpath = $path.Substring(4)
        if (-not (Test-IsVideoPath -Config $Config -Path $vpath)) { continue }
        $ts = '{0}-{1}-{2}T{3}' -f $m.Groups[1].Value, $m.Groups[2].Value, $m.Groups[3].Value, $m.Groups[4].Value
        $events += [pscustomobject]@{ VPath = $vpath; Client = $client; Time = $ts }
    }
    return $events
}

# ---------------------------------------------------------------- 通用

# ---------------------------------------------------------------- AList API

$script:AlistTokenCache = $null

function Get-AlistToken {
    param($Config)
    if ($script:AlistTokenCache) { return $script:AlistTokenCache }
    try {
        $credPath = Join-Path $script:CacheLibRoot '..\alist.credentials.json'
        $cred = Get-Content -LiteralPath $credPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $body = '{"username":"' + $cred.Username + '","password":"' + $cred.Password + '"}'
        $r = Invoke-WebRequest -Uri ([string]$Config.alistBase + '/api/auth/login') -Method Post `
            -Body $body -ContentType 'application/json; charset=utf-8' -UseBasicParsing -TimeoutSec 20
        $j = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json
        if ($j.code -eq 200 -and $j.data -and $j.data.token) { $script:AlistTokenCache = $j.data.token }
    } catch { }
    return $script:AlistTokenCache
}

function Invoke-AlistFsList {
    param($Config, [string]$Path)
    $tok = Get-AlistToken -Config $Config
    if (-not $tok) { return @() }
    try {
        $payload = @{ path = $Path; password = ''; page = 1; per_page = 0; refresh = $false } | ConvertTo-Json -Compress
        $r = Invoke-WebRequest -Uri ([string]$Config.alistBase + '/api/fs/list') -Method Post `
            -Body $payload -Headers @{ Authorization = $tok } `
            -ContentType 'application/json; charset=utf-8' -UseBasicParsing -TimeoutSec 30
        $j = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json
        if ($j.code -ne 200 -or -not $j.data) { return @() }
        return @($j.data.content)
    } catch { return @() }
}

# 查一个目录在 AList 上的状态（用于「网盘源已删除」清理规则）：
#   State='ok' + Names  → 列目录成功；
#   State='notfound'    → 目录明确不存在（AList 报 object not found）；
#   State='error'       → 超时 / 网络错误 / 权限等，结果不确定。
# 绝不能把 error 当 notfound——不确定时调用方必须跳过，避免 AList 抽风导致误删本地缓存。
function Invoke-AlistDirState {
    param($Config, [string]$Path)
    $unknown = [pscustomobject]@{ State = 'error'; Names = @() }
    if ([string]::IsNullOrWhiteSpace($Path)) { return $unknown }
    $tok = Get-AlistToken -Config $Config
    if (-not $tok) { return $unknown }
    try {
        $payload = @{ path = $Path; password = ''; page = 1; per_page = 0; refresh = $false } | ConvertTo-Json -Compress
        $r = Invoke-WebRequest -Uri ([string]$Config.alistBase + '/api/fs/list') -Method Post `
            -Body $payload -Headers @{ Authorization = $tok } `
            -ContentType 'application/json; charset=utf-8' -UseBasicParsing -TimeoutSec 30
        $j = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json
        if ($j.code -eq 200 -and $j.data) {
            $names = @()
            foreach ($e in @($j.data.content)) { $names += [string]$e.name }
            return [pscustomobject]@{ State = 'ok'; Names = $names }
        }
        $msg = [string]$j.message
        if ($msg -match 'object not found|no such file|not exist') { return [pscustomobject]@{ State = 'notfound'; Names = @() } }
        # token 可能过期 / 其它错误：清缓存下次重取，本轮按不确定处理
        $script:AlistTokenCache = $null
        return $unknown
    } catch {
        $script:AlistTokenCache = $null
        return $unknown
    }
}

# ---------------------------------------------------------------- 剧集识别

# 从文件名里认出「第几季第几集」。认不出就返回 null（电影、综艺合集等）。
function Get-EpisodeMarker {
    param([string]$FileName)
    if ([string]::IsNullOrWhiteSpace($FileName)) { return $null }
    $base = [System.IO.Path]::GetFileNameWithoutExtension($FileName)
    $patterns = @(
        @{ Rx = '(?i)S(\d{1,2})[.\s_-]?E(\d{1,4})'; S = 1; E = 2 },
        @{ Rx = '(?i)(?:^|[.\s_-])(?:EP|E|Episode)[.\s_-]?(\d{1,4})(?:[.\s_-]|$)'; S = 0; E = 1 },
        @{ Rx = '第\s*(\d{1,4})\s*[集话]'; S = 0; E = 1 }
    )
    foreach ($p in $patterns) {
        $m = [regex]::Match($base, $p.Rx)
        if ($m.Success) {
            $ep = [int]$m.Groups[$p.E].Value
            $season = 0
            if ($p.S -gt 0) { $season = [int]$m.Groups[$p.S].Value }
            $stem = $base.Substring(0, $m.Index).TrimEnd('.', ' ', '_', '-', '[').ToLower()
            return [pscustomobject]@{ Stem = $stem; Season = $season; Episode = $ep }
        }
    }
    return $null
}

# 找出同目录里紧跟其后的 Count 集。
function Get-SeriesNextEpisodes {
    param($Config, [string]$VPath, [int]$Count)
    if ($Count -le 0) { return @() }
    $parts = $VPath -split '/'
    if ($parts.Count -lt 3) { return @() }
    $fileName = $parts[-1]
    $dirPath = ($parts[0..($parts.Count - 2)]) -join '/'

    $cur = Get-EpisodeMarker -FileName $fileName
    if ($null -eq $cur) { return @() }

    $entries = @(Invoke-AlistFsList -Config $Config -Path $dirPath)
    if ($entries.Count -eq 0) { return @() }

    $cands = @()
    foreach ($e in $entries) {
        if ($e.is_dir) { continue }
        $nm = [string]$e.name
        if (-not (Test-IsVideoPath -Config $Config -Path $nm)) { continue }
        $mk = Get-EpisodeMarker -FileName $nm
        if ($null -eq $mk) { continue }
        if ($mk.Stem -ne $cur.Stem) { continue }
        if ($mk.Season -ne $cur.Season) { continue }
        if ($mk.Episode -le $cur.Episode) { continue }
        if ($mk.Episode -gt ($cur.Episode + $Count)) { continue }
        $cands += [pscustomobject]@{ VPath = ($dirPath + '/' + $nm); Episode = $mk.Episode }
    }
    return @($cands | Sort-Object Episode | Select-Object -First $Count | ForEach-Object { $_.VPath })
}

# ---------------------------------------------------------------- 片单

function Get-WatchlistPath { param($Config) Join-Path $Config.stateDir 'watchlist.json' }

function Read-Watchlist {
    param($Config)
    $p = Get-WatchlistPath -Config $Config
    if (-not (Test-Path -LiteralPath $p)) { return @() }
    try {
        $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $j = $raw | ConvertFrom-Json
        if ($j.PSObject.Properties.Name -contains 'items') { return @($j.items) }
    } catch { }
    return @()
}

function Save-Watchlist {
    param($Config, $Items)
    $p = Get-WatchlistPath -Config $Config
    $json = ([ordered]@{ items = @($Items) }) | ConvertTo-Json -Depth 6
    $tmp = "$p.tmp"
    Write-Utf8NoBom -Path $tmp -Text $json
    Move-Item -LiteralPath $tmp -Destination $p -Force
}

# ---------------------------------------------------------------- 取消墓碑
# 网页上「取消」的任务要留个墓碑，否则：
#   1) 正在跑的 sync 轮次会把内存里的旧 catalog 整份写回，把它复活
#   2) 日志里那条播放记录下次被扫到，又会被重新入队
function Get-TombstonePath { param($Config) Join-Path $Config.stateDir 'cancelled.json' }

function Read-Tombstones {
    param($Config)
    $map = @{}
    $p = Get-TombstonePath -Config $Config
    if (-not (Test-Path -LiteralPath $p)) { return $map }
    try {
        $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return $map }
        $obj = $raw | ConvertFrom-Json
        if ($obj -and ($obj.PSObject.Properties.Name -contains 'items')) {
            foreach ($it in @($obj.items)) {
                if ($it.vpath) { $map[[string]$it.vpath] = [string]$it.at }
            }
        }
    } catch { }
    return $map
}

function Save-Tombstones {
    param($Config, [hashtable]$Map)
    $p = Get-TombstonePath -Config $Config
    $items = @()
    foreach ($k in $Map.Keys) { $items += [pscustomobject]@{ vpath = $k; at = $Map[$k] } }
    $json = ([ordered]@{ items = $items }) | ConvertTo-Json -Depth 4
    $tmp = "$p.tmp"
    Write-Utf8NoBom -Path $tmp -Text $json
    Move-Item -LiteralPath $tmp -Destination $p -Force
}

# ---------------------------------------------------------------- 长路径（>260 字符）
# Windows PowerShell 5.1 / .NET Framework 的 Test-Path / Get-Item / Move-Item / Remove-Item
# 对超过 MAX_PATH(260) 的路径会报 DirectoryNotFoundException（中文长片名 + 【本地】后缀很常见）。
# 这些包装函数用 \\?\ 扩展前缀调用 .NET API，支持最长约 32767 字符。

function ConvertTo-LongPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
    if ($Path.StartsWith('\\?\')) { return $Path }
    if ($Path.StartsWith('\\')) { return ('\\?\UNC\' + $Path.Substring(2)) }
    if ($Path -match '^[A-Za-z]:[\\/]') { return ('\\?\' + $Path) }
    return $Path
}

function Test-FileLong {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    try { return [System.IO.File]::Exists((ConvertTo-LongPath $Path)) } catch { return $false }
}

function Get-FileLengthLong {
    param([string]$Path)
    if (-not (Test-FileLong $Path)) { return 0L }
    try { return [long](New-Object System.IO.FileInfo((ConvertTo-LongPath $Path))).Length } catch { return 0L }
}

function Ensure-DirectoryLong {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $lp = ConvertTo-LongPath $Path
    if (-not [System.IO.Directory]::Exists($lp)) { [void][System.IO.Directory]::CreateDirectory($lp) }
}

function Move-FileLong {
    param([string]$Source, [string]$Destination, [switch]$Force)
    $s = ConvertTo-LongPath $Source
    $d = ConvertTo-LongPath $Destination
    if ($Force -and [System.IO.File]::Exists($d)) { [System.IO.File]::Delete($d) }
    [System.IO.File]::Move($s, $d)
}

function Remove-FileLong {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $lp = ConvertTo-LongPath $Path
    if ([System.IO.File]::Exists($lp)) { [System.IO.File]::Delete($lp) }
}

# ---------------------------------------------------------------- 目录/字幕清理（长路径安全）

# 与 cache-sync.ps1 Save-Sidecars 的白名单一致
$script:CacheSubtitleExts = @('.ass', '.srt', '.ssa', '.sup', '.idx', '.sub')

# 长路径安全地列出目录下一层条目（文件 + 目录），不跟随 reparse point
function Get-ChildEntriesLong {
    param([string]$Path)
    $out = @()
    if ([string]::IsNullOrWhiteSpace($Path)) { return $out }
    $lp = ConvertTo-LongPath $Path
    if (-not [System.IO.Directory]::Exists($lp)) { return $out }
    foreach ($f in [System.IO.Directory]::GetFiles($lp)) {
        $n = [System.IO.Path]::GetFileName($f)
        $out += [pscustomobject]@{ Name = $n; FullName = (Join-Path $Path $n); IsDir = $false; IsReparse = $false }
    }
    foreach ($d in [System.IO.Directory]::GetDirectories($lp)) {
        $n = [System.IO.Path]::GetFileName($d)
        $isReparse = $false
        try { $isReparse = (([System.IO.File]::GetAttributes($d) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) } catch { $isReparse = $true }
        $out += [pscustomobject]@{ Name = $n; FullName = (Join-Path $Path $n); IsDir = $true; IsReparse = $isReparse }
    }
    return $out
}

# 长路径安全地枚举目录树（不含根自身）：跳过 junction/符号链接（reparse point），
# 返回按路径长度从深到浅排序的目录全路径，便于自底向上删空目录。
function Get-DirTreeLong {
    param([string]$Root)
    $all = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($Root)) { return @() }
    $stack = New-Object System.Collections.Stack
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $cur = [string]$stack.Pop()
        foreach ($e in @(Get-ChildEntriesLong -Path $cur)) {
            if (-not $e.IsDir -or $e.IsReparse) { continue }
            [void]$all.Add([string]$e.FullName)
            $stack.Push([string]$e.FullName)
        }
    }
    return @($all | Sort-Object -Property @{ Expression = { ([string]$_).Length }; Descending = $true })
}

# 删除视频同目录、同基名的外挂字幕（.srt/.ass/.ssa/.sup/.idx/.sub）。
# 字幕命名 = 视频名（含 localNameSuffix，如【本地】）的主干 + 字幕剩余部分（见 Save-Sidecars），
# 即文件名以「视频名去掉扩展名 + '.'」开头；目录内其他文件一律不动。返回删除个数。
function Remove-VideoSidecarsLong {
    param([string]$VideoPath)
    $removed = 0
    if ([string]::IsNullOrWhiteSpace($VideoPath)) { return 0 }
    $dir = Split-Path -Parent $VideoPath
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($VideoPath)
    if ([string]::IsNullOrEmpty($dir) -or [string]::IsNullOrEmpty($stem)) { return 0 }
    $prefix = $stem + '.'
    foreach ($e in @(Get-ChildEntriesLong -Path $dir)) {
        if ($e.IsDir) { continue }
        $en = [string]$e.Name
        $ext = [System.IO.Path]::GetExtension($en).ToLower()
        if ($script:CacheSubtitleExts -notcontains $ext) { continue }
        if (-not $en.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
        try { Remove-FileLong ([string]$e.FullName); $removed++ } catch { }
    }
    return $removed
}

# ---------------------------------------------------------------- 稀疏文件

# 把文件标记为稀疏（FSCTL_SET_SPARSE）。
# 必须做：按块并发写同一个文件时，如果不稀疏，写到第 3 块的起点就会让文件
# 立刻长到 28GB 并真占 28GB 磁盘（NTFS 会把中间的洞补零）。
function Enable-SparseFile {
    param([string]$Path)
    if (-not ('CacheSparse' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;

public static class CacheSparse
{
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DeviceIoControl(IntPtr hDevice, uint dwIoControlCode,
        IntPtr lpInBuffer, uint nInBufferSize, IntPtr lpOutBuffer, uint nOutBufferSize,
        out uint lpBytesReturned, IntPtr lpOverlapped);

    private const uint FSCTL_SET_SPARSE = 0x000900C4;

    public static bool Mark(string path)
    {
        using (var fs = new FileStream(path, FileMode.OpenOrCreate, FileAccess.Write, FileShare.ReadWrite))
        {
            uint ret;
            return DeviceIoControl(fs.SafeFileHandle.DangerousGetHandle(), FSCTL_SET_SPARSE,
                IntPtr.Zero, 0, IntPtr.Zero, 0, out ret, IntPtr.Zero);
        }
    }
}
'@ -ErrorAction Stop
    }
    return [CacheSparse]::Mark($Path)
}

function Format-Size([double]$b) {    if ($b -ge 1GB) { return ('{0:N2} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
    if ($b -ge 1KB) { return ('{0:N0} KB' -f ($b / 1KB)) }
    return ('{0:N0} B' -f $b)
}

function Get-DirectoryBytes {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 0L }
    $sum = 0L
    Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue |
        ForEach-Object { $sum += $_.Length }
    return $sum
}
