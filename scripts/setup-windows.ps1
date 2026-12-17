# Reelcache 影仓 · 交互式安装向导（Windows / PowerShell 5.1+）
# 目标：小白双击 scripts\setup-windows.cmd 后，按提示回车即可完成：
#   检查 Node → 连 AList → 选片源挂载 → 建/校验本地缓存挂载 → 写配置 → 可选装开机自启 → 自检
# 支持非交互参数（测试/自动化）：见 param()。

[CmdletBinding()]
param(
    [string]$HomeDir = '',
    [string]$AlistBase = '',
    [string]$AlistUser = 'admin',
    [string]$AlistPassword = '',
    [string]$SourceMount = '',
    [string]$CacheMount = '/★本地缓存★',
    [string]$CacheRoot = '',
    [switch]$CreateCacheMount,
    [switch]$SkipAlistCheck,
    [switch]$SkipInstall,
    [switch]$NonInteractive
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
if ([string]::IsNullOrEmpty($here)) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
$Repo = Split-Path -Parent $here
if ([string]::IsNullOrWhiteSpace($HomeDir)) { $HomeDir = $Repo }
$HomeDir = [System.IO.Path]::GetFullPath($HomeDir)

function Write-Step([string]$msg) { Write-Host ("`n== " + $msg) -ForegroundColor Cyan }
function Write-Ok([string]$msg) { Write-Host ("  [OK] " + $msg) -ForegroundColor Green }
function Write-Warn([string]$msg) { Write-Host ("  [注意] " + $msg) -ForegroundColor Yellow }
function Write-Fail([string]$msg) { Write-Host ("  [失败] " + $msg) -ForegroundColor Red }

function Stop-Wizard([string]$msg, [string]$hint = '') {
    Write-Fail $msg
    if ($hint) { Write-Host ("  提示：" + $hint) -ForegroundColor Yellow }
    exit 1
}

function Ask-Text([string]$prompt, [string]$default = '') {
    if ($NonInteractive) { return $default }
    $suffix = ''
    if (-not [string]::IsNullOrEmpty($default)) { $suffix = " [$default]" }
    $v = Read-Host ($prompt + $suffix)
    if ([string]::IsNullOrWhiteSpace($v)) { return $default }
    return $v.Trim()
}

function Ask-YesNo([string]$prompt, [bool]$defaultYes = $true) {
    if ($NonInteractive) { return $defaultYes }
    if ($defaultYes) { $v = Ask-Text ($prompt + ' (Y/n)') 'Y' }
    else { $v = Ask-Text ($prompt + ' (y/N)') 'N' }
    return ($v -match '^(y|yes|是|好|1)$')
}

function Write-Utf8NoBom([string]$path, [string]$text) {
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($path, $text, $enc)
}

Write-Host '====================================================' -ForegroundColor DarkCyan
Write-Host '        Reelcache · 影仓   安装向导 (Windows)' -ForegroundColor Cyan
Write-Host '====================================================' -ForegroundColor DarkCyan
Write-Host ("仓库目录: " + $Repo)
Write-Host ("配置目录: " + $HomeDir)

# ---------------------------------------------------------------- 1. Node.js
Write-Step '1/6 检查 Node.js'
$nodeCmd = Get-Command node.exe -ErrorAction SilentlyContinue
if ($null -eq $nodeCmd -and $null -ne (Get-Command node -ErrorAction SilentlyContinue)) { $nodeCmd = Get-Command node -ErrorAction SilentlyContinue }
if ($null -eq $nodeCmd) {
    Stop-Wizard '没有找到 Node.js。' '先安装 Node.js 18 LTS 或更新版本（https://nodejs.org/zh-cn/download ，Windows 安装包一路下一步），装完重开这个窗口再运行。'
}
$nodeVer = (& node --version 2>$null | Out-String).Trim()
$major = 0
if ($nodeVer -match '^v(\d+)') { $major = [int]$Matches[1] }
if ($major -lt 18) { Stop-Wizard ("Node.js 版本太低：" + $nodeVer) '请升级到 Node.js 18 LTS 或更新版本后重跑。' }
Write-Ok ("Node.js " + $nodeVer)

# ---------------------------------------------------------------- 2. AList 连接信息
Write-Step '2/6 连接 AList'
if ([string]::IsNullOrWhiteSpace($AlistBase)) { $AlistBase = Ask-Text 'AList 地址（本机默认 http://127.0.0.1:5244）' 'http://127.0.0.1:5244' }
$AlistBase = $AlistBase.Trim().TrimEnd('/')
if ([string]::IsNullOrWhiteSpace($AlistBase)) { $AlistBase = 'http://127.0.0.1:5244' }
if ([string]::IsNullOrWhiteSpace($AlistUser)) { $AlistUser = Ask-Text 'AList 用户名' 'admin' }
if ([string]::IsNullOrWhiteSpace($AlistPassword)) {
    if ($NonInteractive) { Stop-Wizard '非交互模式必须提供 -AlistPassword。' }
    $sec = Read-Host 'AList 密码（输入时不显示）' -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try { $AlistPassword = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}
if ([string]::IsNullOrWhiteSpace($AlistPassword)) { Stop-Wizard '密码不能为空。' }

$token = ''
$storages = @()
if (-not $SkipAlistCheck) {
    try {
        $login = Invoke-RestMethod -Method Post -Uri ($AlistBase + '/api/auth/login') -ContentType 'application/json' -Body (@{ username = $AlistUser; password = $AlistPassword } | ConvertTo-Json -Compress) -TimeoutSec 12
    } catch {
        Stop-Wizard ("连不上 AList：" + $AlistBase + "（" + $_.Exception.Message.Split("`n")[0] + "）") '确认 AList 已经启动、地址和端口正确（默认 5244）；如果是别的主机，写完整地址如 http://192.168.3.8:5244。'
    }
    if ($null -eq $login -or $login.code -ne 200 -or [string]::IsNullOrWhiteSpace([string]$login.data.token)) {
        $m = ''; if ($login) { $m = [string]$login.message }
        Stop-Wizard ('AList 登录失败：' + $m) '确认用户名/密码是 AList 管理员的；忘记密码可在 AList 程序目录执行 alist admin set 新密码。'
    }
    $token = [string]$login.data.token
    Write-Ok ("AList 登录成功：" + $AlistBase)
    try {
        $stRes = Invoke-RestMethod -Uri ($AlistBase + '/api/admin/storage/list') -Headers @{ Authorization = $token } -TimeoutSec 12
        $storages = @($stRes.data.content)
    } catch { $storages = @() }
}
$srcHeaders = @{}
if ($token -ne '') { $srcHeaders['Authorization'] = $token }

# ---------------------------------------------------------------- 3. 片源挂载
Write-Step '3/6 选择片源挂载（网盘在 AList 里的路径）'
$enabled = @($storages | Where-Object { $_.disabled -ne $true })
if ($enabled.Count -gt 0) {
    Write-Host '  AList 中已有挂载：' -ForegroundColor DarkGray
    foreach ($s in $enabled) {
        $stTxt = ([string]$s.status -split "`n")[0]
        Write-Host ("    - " + [string]$s.mount_path + "  [" + [string]$s.driver + "]  " + $stTxt) -ForegroundColor DarkGray
    }
}
if ([string]::IsNullOrWhiteSpace($SourceMount)) {
    $defaultSource = ''
    foreach ($s in $enabled) {
        $mp = [string]$s.mount_path
        if ($mp -and $mp -ne '/' -and ([string]$s.driver -ne 'Local')) { $defaultSource = $mp; break }
    }
    if ($defaultSource -eq '') { $defaultSource = '/quark' }
    if (-not $NonInteractive -and $defaultSource -eq '/quark' -and -not ($enabled | Where-Object { $_.mount_path -eq '/quark' })) {
        foreach ($s in $enabled) { if ([string]$s.mount_path -ne '/' -and ([string]$s.driver -ne 'Local')) { $defaultSource = [string]$s.mount_path; break } }
    }
    $SourceMount = Ask-Text '用哪个挂载当片源？（填挂载路径，如 /quark）' $defaultSource
}
if ([string]::IsNullOrWhiteSpace($SourceMount) -or -not $SourceMount.StartsWith('/')) {
    Stop-Wizard ("片源挂载路径格式不对：" + $SourceMount) '应该以 / 开头，例如 /quark。可以先在 AList 管理页添加并登录好夸克TV 挂载。'
}
if ($enabled.Count -gt 0 -and -not ($enabled | Where-Object { [string]$_.mount_path -eq $SourceMount })) {
    Write-Warn ("AList 里没找到挂载 " + $SourceMount + "（可能拼写不同），仍按你输入的路径继续。")
}
if (-not $SkipAlistCheck) {
    $listBody = @{ path = $SourceMount; password = ''; page = 1; per_page = 20 } | ConvertTo-Json -Compress
    try {
        $chk = Invoke-RestMethod -Method Post -Uri ($AlistBase + '/api/fs/list') -Headers $srcHeaders -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($listBody)) -TimeoutSec 25
        if ($chk.code -ne 200) {
            $msg = [string]$chk.message
            $hint = '先在 AList 管理页把片源挂载配置好并能列出文件。夸克TV 驱动要求：手机夸克 App 扫码确认后，在 AList 里点该存储的“禁用→启用”（不要在编辑页点保存）；报“设备数超限”时到手机夸克 App 登录设备管理解绑旧 TV 设备。'
            Stop-Wizard ("片源挂载 " + $SourceMount + " 读取失败：" + $msg) $hint
        }
        $cnt = @($chk.data.content).Count
        Write-Ok ("片源挂载 " + $SourceMount + " 可访问（根目录 " + $cnt + " 项）")
    } catch {
        Stop-Wizard ("读取片源挂载 " + $SourceMount + " 失败：" + $_.Exception.Message.Split("`n")[0]) '确认 AList 正在运行、挂载已经授权；也可以先手动打开 AList 网页确认 ' + $SourceMount + ' 能看到文件。'
    }
}

# ---------------------------------------------------------------- 4. 缓存目录与本地挂载
Write-Step '4/6 缓存目录与本地挂载（电视播放本地副本用）'
if ([string]::IsNullOrWhiteSpace($CacheRoot)) {
    $defRoot = 'D:\MediaCache'
    if (-not (Test-Path -LiteralPath 'D:\')) {
        if (Test-Path -LiteralPath 'E:\') { $defRoot = 'E:\MediaCache' }
        else { $defRoot = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'ReelcacheCache') }
    }
    $CacheRoot = Ask-Text '把缓存放在哪个目录？（需要较大空间）' $defRoot
}
$CacheRoot = [System.IO.Path]::GetFullPath($CacheRoot.Trim())
$rootQual = [System.IO.Path]::GetPathRoot($CacheRoot)
if ($CacheRoot.TrimEnd('\') -eq $rootQual.TrimEnd('\')) { Stop-Wizard '不能直接用磁盘根目录当缓存目录，请填如 D:\MediaCache。' }
$contentDir = Join-Path $CacheRoot 'content'
$stateDir = Join-Path $CacheRoot 'state'
$partsDir = Join-Path $CacheRoot 'parts'
foreach ($d in @($CacheRoot, $contentDir, $stateDir, $partsDir)) {
    try { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }
    catch { Stop-Wizard ("无法创建目录：" + $d + "（" + $_.Exception.Message.Split("`n")[0] + "）") '换一个有写权限的目录（如 D:\MediaCache），或检查磁盘是否只读。' }
}
Write-Ok ("缓存目录已就绪：" + $CacheRoot)

if ([string]::IsNullOrWhiteSpace($CacheMount)) { $CacheMount = '/★本地缓存★' }
if (-not $CacheMount.StartsWith('/')) { Stop-Wizard ("本地缓存挂载路径格式不对：" + $CacheMount) '应该以 / 开头，例如 /★本地缓存★ 或 /local-cache。' }

if (-not $SkipAlistCheck) {
    $cacheSt = @($storages | Where-Object { [string]$_.mount_path -eq $CacheMount }) | Select-Object -First 1
    if ($null -ne $cacheSt) {
        $addObj = $null
        try { $addObj = $cacheSt.addition | ConvertFrom-Json } catch { }
        $existingRoot = ''
        if ($null -ne $addObj -and $addObj.PSObject.Properties.Name -contains 'root_folder_path') { $existingRoot = [string]$addObj.root_folder_path }
        if ([string]$cacheSt.driver -eq 'Local' -and $existingRoot.TrimEnd('\').ToLower() -eq $contentDir.TrimEnd('\').ToLower()) {
            Write-Ok ("AList 里已有本地缓存挂载 " + $CacheMount + " → " + $contentDir)
        } elseif ([string]$cacheSt.driver -eq 'Local') {
            Stop-Wizard ("AList 里已有挂载 " + $CacheMount + "，但它指向的不是 " + $contentDir + "（当前：" + $existingRoot + "）。") '请在 AList 管理页把该 Local 存储的“根文件夹路径”改成 ' + $contentDir + '，或者在向导里改用别的挂载名（如 /local-cache）重跑。'
        } else {
            Stop-Wizard ("AList 里的 " + $CacheMount + " 已被 " + [string]$cacheSt.driver + " 驱动占用。") '在向导里改用别的本地挂载名（如 /local-cache），或在 AList 里删除冲突挂载后重跑。'
        }
    } else {
        $doCreate = $CreateCacheMount
        if (-not $CreateCacheMount) {
            $doCreate = Ask-YesNo ("AList 里还没有本地缓存挂载。现在自动创建 " + $CacheMount + " → " + $contentDir + " ？") $true
        }
        if ($doCreate) {
            $addJson = @{ root_folder_path = $contentDir; thumbnail = $false; use_ffmpeg = $false; thumb_cache_folder = ''; thumb_concurrency = '16'; thumb_pixel = '320'; video_thumb_pos = '20%'; show_hidden = $false; mkdir_perm = '755' } | ConvertTo-Json -Compress
            $body = @{ mount_path = $CacheMount; order = 0; remark = 'Reelcache local cache (auto setup)'; cache_expiration = 30; web_proxy = $false; webdav_policy = 'native_proxy'; down_proxy_url = ''; down_proxy_sign = $true; extract_folder = 'front'; enable_sign = $false; driver = 'Local'; order_by = 'name'; order_direction = 'asc'; addition = $addJson; status = 'work' } | ConvertTo-Json -Depth 4 -Compress
            try {
                $cr = Invoke-RestMethod -Method Post -Uri ($AlistBase + '/api/admin/storage/create') -Headers $srcHeaders -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 20
                if ($cr.code -eq 200) { Write-Ok ("已在 AList 创建本地缓存挂载 " + $CacheMount + " → " + $contentDir) }
                else { Write-Warn ("自动创建本地缓存挂载失败：" + [string]$cr.message + "。可以稍后在 AList 管理页手动添加 Local 存储挂载到 " + $contentDir) }
            } catch {
                Write-Warn ("自动创建本地缓存挂载失败：" + $_.Exception.Message.Split("`n")[0] + "。可以稍后在 AList 管理页手动添加 Local 存储挂载到 " + $contentDir)
            }
        } else {
            Write-Warn ("你没有创建本地缓存挂载 " + $CacheMount + "；电视将无法通过 AList 播放本地缓存副本。之后可在 AList 管理页手动添加 Local 存储指向 " + $contentDir)
        }
    }
}

# ---------------------------------------------------------------- 5. 写配置
Write-Step '5/6 写入配置文件'
$credPath = Join-Path $HomeDir 'alist.credentials.json'
$cfgPath = Join-Path $HomeDir 'cache-config.json'
$tplPath = Join-Path $Repo 'examples\cache-config.example.json'
if (-not (Test-Path -LiteralPath $tplPath)) { Stop-Wizard ("找不到模板：" + $tplPath) '确认你是从完整仓库运行的（examples 目录不能缺）。' }

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
foreach ($f in @($credPath, $cfgPath)) {
    if (Test-Path -LiteralPath $f) {
        $bak = $f + '.bak-' + $stamp
        Copy-Item -LiteralPath $f -Destination $bak -Force
        Write-Host ("  已有文件已备份：" + (Split-Path -Leaf $bak)) -ForegroundColor DarkGray
    }
}
$credObj = [ordered]@{ BaseUrl = $AlistBase; Username = $AlistUser; Password = $AlistPassword }
Write-Utf8NoBom $credPath ($credObj | ConvertTo-Json)

$cfg = Get-Content -LiteralPath $tplPath -Raw -Encoding UTF8 | ConvertFrom-Json
$cfg.cacheRoot = $CacheRoot
$cfg.contentDir = $contentDir
$cfg.stateDir = $stateDir
$cfg.alistBase = $AlistBase
$cfg.sourceMount = $SourceMount
$cfg.cacheMount = $CacheMount
$drive = ([System.IO.Path]::GetPathRoot($contentDir)).TrimEnd('\').TrimEnd(':')
$rootInfo = [pscustomobject]@{ path = $contentDir; drive = $drive; label = ($drive + '盘'); partsDir = $partsDir }
$cfg | Add-Member -NotePropertyName contentRoots -NotePropertyValue @($rootInfo) -Force
$cfg | Add-Member -NotePropertyName alistLog -NotePropertyValue '' -Force
Write-Utf8NoBom $cfgPath ($cfg | ConvertTo-Json -Depth 8)

# 校验写出的 JSON 能被解析且无 BOM
foreach ($f in @($credPath, $cfgPath)) {
    $bytes = [System.IO.File]::ReadAllBytes($f)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { Stop-Wizard ("写出的文件带 BOM：" + $f) }
    try { [void](Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json) }
    catch { Stop-Wizard ("写出的 JSON 无法解析：" + $f + "（" + $_.Exception.Message + "）") }
}
Write-Ok ("已写入凭据：" + $credPath)
Write-Ok ("已写入配置：" + $cfgPath)
Write-Ok ("片源 " + $SourceMount + " → 缓存 " + $CacheMount + " (" + $contentDir + ")")

# ---------------------------------------------------------------- 6. 可选安装开机自启
Write-Step '6/6 开机自启与自检'
$installedTasks = $false
if ($SkipInstall) {
    Write-Host '  已跳过计划任务安装（-SkipInstall）。' -ForegroundColor DarkGray
} else {
    if ($NonInteractive) {
        Write-Host '  非交互模式：跳过计划任务安装。' -ForegroundColor DarkGray
    } elseif (Ask-YesNo '现在安装下载守护进程（开机自启，需要管理员权限）？' $true) {
        $installScript = Join-Path $PSScriptRoot 'install-windows.ps1'
        $isAdmin = $false
        try {
            $id = [Security.Principal.WindowsIdentity]::GetCurrent()
            $pr = New-Object Security.Principal.WindowsPrincipal($id)
            $isAdmin = $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        } catch { }
        try {
            if ($isAdmin) {
                & $installScript -ConfigFile $cfgPath
            } else {
                Write-Host '  需要管理员权限，即将弹出 UAC 窗口，请点“是”...' -ForegroundColor Yellow
                $p = Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $installScript, '-ConfigFile', $cfgPath) -PassThru -Wait
                if ($p.ExitCode -ne 0) { throw ('install-windows.ps1 退出码 ' + $p.ExitCode) }
            }
            $installedTasks = $true
            Write-Ok '计划任务已安装（Reelcache-Daemon / Reelcache-Sync）'
        } catch {
            Write-Warn ("自动安装计划任务失败：" + $_.Exception.Message.Split("`n")[0])
            Write-Host ("  稍后可用管理员 PowerShell 手动执行：powershell -ExecutionPolicy Bypass -File `"" + $installScript + "`" -ConfigFile `"" + $cfgPath + "`"") -ForegroundColor Yellow
        }
    }
}

# 跑一次 doctor（配置/凭据/AList 项）
$oldHome = $env:REELCACHE_HOME
try {
    $env:REELCACHE_HOME = $HomeDir
    Write-Host ''
    & node (Join-Path $PSScriptRoot 'doctor.mjs')
    $docCode = $LASTEXITCODE
} finally {
    if ($null -eq $oldHome) { Remove-Item Env:REELCACHE_HOME -ErrorAction SilentlyContinue } else { $env:REELCACHE_HOME = $oldHome }
}

Write-Host ''
Write-Host '====================================================' -ForegroundColor DarkCyan
if ($docCode -ne 0) {
    Write-Host '向导完成，但自检有失败项：请按上面红色的提示修一下，再双击 scripts\doctor.cmd 复查。' -ForegroundColor Yellow
} else {
    Write-Host '向导完成！' -ForegroundColor Green
}
Write-Host '接下来：'
Write-Host '  1) 双击 scripts\start-console.cmd 启动控制台（窗口保持开着）'
Write-Host '  2) 浏览器打开  http://127.0.0.1:8088'
Write-Host '  3) 片库为空时点标题右侧的「重建索引」'
Write-Host '  4) 以后想自检：双击 scripts\doctor.cmd'
Write-Host '====================================================' -ForegroundColor DarkCyan
if ($installedTasks) { Write-Host '提示：下载守护进程已开机自启；重启电脑后也无需重新安装。' -ForegroundColor DarkGray }
exit 0
