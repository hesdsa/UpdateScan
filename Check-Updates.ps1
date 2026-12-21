#Requires -Version 5.1
<#
.SYNOPSIS
    每日更新扫描：盘点本机全部软件与驱动，并检查可用更新。

.DESCRIPTION
    扫描内容：
      1) 已安装软件清单   —— 注册表 Uninstall 键（64 位 / 32 位 / 当前用户）
      2) 可升级应用程序   —— winget upgrade（-Install 时自动升级全部可升级应用）
      3) Windows 更新     —— 系统更新 / 驱动更新 / 病毒定义（Windows Update COM 接口，微软按本机硬件与版本下发适用项）
      4) 第三方驱动清单   —— Win32_PnPSignedDriver
      5) Windows 组件     —— PowerShell / .NET / Edge / VC++ 运行库等（只查本机已安装组件的版本对照）
    每次运行在 %USERPROFILE%\UpdateScan\<时间戳>\ 下生成：
      Summary.txt  摘要 | *.csv 明细清单 | Scan.log 完整日志
    并自动清理 30 天前的旧报告。
    退出码：0 = 无可用更新；1 = 发现可用更新；2 = 运行中出现错误。
    性能与稳定性设计：
      - Windows 更新搜索在后台作业中与其它检查并行执行，搜索阶段有 12 分钟看门狗
      - winget 并发安装的每个作业有 30 分钟看门狗，不会再因网络挂起无限等待
      - 组件目录查询走本地缓存（.catalog，12 小时）+ 并发查询
    依赖同目录的 UpdateScan.Shared.psm1（与图形界面共用）与 Config.ps1。
    注意：本文件需保存为 UTF-8 with BOM 编码（Windows PowerShell 5.1 要求）。

.EXAMPLE
    .\Check-Updates.ps1                     # 仅检查并生成报告
    .\Check-Updates.ps1 -Interactive        # 扫描电脑配置、软件、驱动后，按编号交互勾选要更新的项目
    .\Check-Updates.ps1 -Install            # 检查并自动安装更新（需管理员）
    .\Check-Updates.ps1 -CleanJunk          # 检查并顺带清理常规垃圾文件
    .\Check-Updates.ps1 -SkipWindowsUpdate  # 跳过 Windows 更新检查
    .\Check-Updates.ps1 -SkipComponents     # 跳过 Windows 组件检查
#>
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Interactive,
    [switch]$SkipWinget,
    [switch]$SkipWindowsUpdate,
    [switch]$SkipDriverInventory,
    [switch]$SkipComponents,
    [switch]$OnceDaily,
    [switch]$CleanJunk,
    [ValidateRange(1, 8)]
    [int]$MaxParallel = 4,
    [string]$ExcludeKeywords = '',
    [switch]$NoManualDriverFallback,
    [string]$ReportRoot = (Join-Path $env:USERPROFILE 'UpdateScan')
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
$script:HadErrors      = $false
# 让 winget 的 UTF-8 输出被正确解码（中文包名不乱码）
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

# ---------- 配置读取（统一模块：排除清单 + 报告保留天数 + 并发路数） ----------
$baseDir  = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$keepDays = 30
$cfgMax   = 0
$junkAgeHours = 24
$autoRestore = $true
# 单个 Windows 更新允许自动下载的最大体积（默认 2GB；0=不限制，可在 config.ini 用 WuMaxAutoDownloadMB 调整）
$wuMaxDlBytes = [int64]2048MB
$configModule = Join-Path $baseDir 'Config.ps1'
if (Test-Path $configModule) {
    . $configModule
    $usCfg = Read-UpdateScanConfig -BaseDir $baseDir
    if ("$($usCfg.KeepDays)" -match '^\d+$')    { $keepDays = [int]$Matches[0] }
    if ("$($usCfg.MaxParallel)" -match '^[1-8]$') { $cfgMax = [int]$Matches[0] }
    if ("$($usCfg.JunkMinAgeHours)" -match '^\d+$') { $junkAgeHours = [Math]::Max(0, [int]$Matches[0]) }
    if ("$($usCfg.AutoRestorePoint)" -eq 'false') { $autoRestore = $false }
    if ("$($usCfg.WuMaxAutoDownloadMB)" -match '^\d+$') { $wuMaxDlBytes = [int64]$Matches[0] * 1MB }
    # Excludes（关键词，菜单设置）与 SkipApps（应用 ID，图形界面设置）合并：
    # 无论在哪一端设置「永不更新」，自动升级时都受到保护
    if (-not $ExcludeKeywords) {
        $parts = @()
        if ($usCfg.Excludes) { $parts += [string]$usCfg.Excludes }
        if ($usCfg.SkipApps) { $parts += [string]$usCfg.SkipApps }
        $ExcludeKeywords = ($parts | Where-Object { $_ }) -join ';'
    }
} else {
    # 模块缺失时的最小回退：仍能读旧格式 config.ini，不至于让每日任务整体失败
    $cfgFile = Join-Path $baseDir 'config.ini'
    if (Test-Path $cfgFile) {
        foreach ($line in (Get-Content $cfgFile -Encoding UTF8)) {
            if (-not $ExcludeKeywords -and $line -match '^\s*Excludes\s*=\s*(.+)$') { $ExcludeKeywords = $Matches[1].Trim() }
            if ($line -match '^\s*KeepDays\s*=\s*(\d+)\s*$')    { $keepDays = [int]$Matches[1] }
            if ($line -match '^\s*MaxParallel\s*=\s*(\d+)\s*$') { $cfgMax   = [int]$Matches[1] }
            if ($line -match '^\s*WuMaxAutoDownloadMB\s*=\s*(\d+)\s*$') { $wuMaxDlBytes = [int64]$Matches[1] * 1MB }
        }
    }
}
if ($cfgMax -ge 1 -and $cfgMax -le 8 -and -not $PSBoundParameters.ContainsKey('MaxParallel')) { $MaxParallel = $cfgMax }

# ---------- 共享模块（引擎与 GUI 共用的解析 / 搜索 / 安装逻辑） ----------
$sharedModule = Join-Path $baseDir 'UpdateScan.Shared.psm1'
if (-not (Test-Path $sharedModule)) {
    Write-Host "[错误] 缺少共享模块: $sharedModule（请保持整个 UpdateScan 文件夹完整）" -ForegroundColor Red
    exit 2
}
Import-Module $sharedModule -Force

# ---------- 智能跳过列表：winget 报"新版本不适配本机"的包 30 天内不再尝试（仍出现在报告中并标注） ----------
$skipFile = Join-Path $ReportRoot '.skipapps'
$skipMap  = @{}
if (Test-Path $skipFile) {
    foreach ($line in (Get-Content $skipFile -Encoding UTF8)) {
        if ($line -match '^(.+)\|(\d{4}-\d{2}-\d{2})\|(.*)$') {
            $sid = $Matches[1].Trim(); $exp = $Matches[2]; $rsn = $Matches[3]
            try { if ([datetime]$exp -ge (Get-Date).Date) { $skipMap[$sid] = @{ Exp = $exp; Reason = $rsn } } } catch { }
        }
    }
}
$runStart = Get-Date
$excludeList = @($ExcludeKeywords -split '[;；,，]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })

function Test-Excluded {
    param($App)
    return (Test-UpdateScanExcluded -Name $App.Name -Id $App.Id -Tokens $excludeList)
}

function Test-AppInstallSucceeded {
    param($Result)
    if ($null -eq $Result) { return $false }
    if ($Result.PSObject.Properties['Ok']) { return [bool]$Result.Ok }
    return ([string]$Result.ExitCode -eq '0')
}

# ---------- 计数与状态初始化 ----------
$softwareCount = 0
$appCount      = 0
$appPending    = 0
$autoCount     = 0
$directCount   = 0
$manualCount   = 0
$steamCount    = 0
$resourceCount = 0
$storeCount    = 0
$excludedCount = 0
$autoSkipped   = 0
$wuCount       = 0
$wuDriverCount = 0
$wuSecCount    = 0
$driverCount    = 0
$componentCount = 0
$compPending    = 0
$needReboot     = $false
$installRan     = $false
$publisherQueryCount = 0
$publisherQueryFailures = 0
$appInstallBlocked = $false
$appBlockedReason = ''
$appBlockedCount = 0
$appInstallOk = 0
$appInstallFail = 0
$appResults = @()

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

# ---------- 目录与日志 ----------
$stamp       = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$runDir      = Join-Path $ReportRoot $stamp
$summaryTxt  = Join-Path $runDir 'Summary.txt'
$softwareCsv = Join-Path $runDir 'Software.csv'
$appUpdCsv   = Join-Path $runDir 'AppUpdates.csv'
$wuUpdCsv    = Join-Path $runDir 'WindowsUpdates.csv'
$driverCsv   = Join-Path $runDir 'Drivers.csv'
$driverStoreCsv = Join-Path $runDir 'DriverStore.csv'
$compCsv     = Join-Path $runDir 'Components.csv'
$appInstCsv  = Join-Path $runDir 'AppInstallResults.csv'
$logFile     = Join-Path $runDir 'Scan.log'

foreach ($d in @($ReportRoot, $runDir)) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# 清理过期报告（只删除本脚本生成的时间戳目录）
Get-ChildItem $ReportRoot -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}_\d{6}$' -and $_.CreationTime -lt (Get-Date).AddDays(-$keepDays) } |
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue

# 每天只跑一次守护（配合计划任务的开机补跑触发器；手动运行不带 -OnceDaily 不受限）
# .lastrun 第 1 行是日期，第 2 行是结果（ok / failed）：失败的日子允许补跑重试
$stateFile = Join-Path $ReportRoot '.lastrun'
if ($OnceDaily -and (Test-Path $stateFile)) {
    $lastDay = ''; $lastStatus = 'ok'
    try {
        $stLines = @(Get-Content $stateFile -ErrorAction Stop)
        if ($stLines.Count -ge 1) { $lastDay = $stLines[0].Trim() }
        if ($stLines.Count -ge 2) { $lastStatus = $stLines[1].Trim() }
    } catch { }
    if ($lastDay -eq (Get-Date -Format 'yyyy-MM-dd') -and $lastStatus -ne 'failed') {
        Write-Host '今天已经完成过扫描，跳过本次（开机补跑触发）。'
        # 清掉刚创建的空报告目录，不留垃圾
        if (@(Get-ChildItem $runDir -ErrorAction SilentlyContinue).Count -eq 0) { Remove-Item $runDir -Force -ErrorAction SilentlyContinue }
        exit 0
    }
    if ($lastDay -eq (Get-Date -Format 'yyyy-MM-dd') -and $lastStatus -eq 'failed') {
        Write-Host '今天上次运行出错，本次补跑重试。'
    }
}

try { Start-Transcript -Path $logFile | Out-Null } catch { Write-Warning ('无法启动日志记录（Scan.log 本次缺失）: ' + $_.Exception.Message) }

# ---------------- 辅助函数 ----------------
function Write-Section {
    param([string]$Title)
    Write-Host ''
    Write-Host ('=' * 62)
    Write-Host "  $Title"
    Write-Host ('=' * 62)
}

function Export-SafeCsv {
    param($Data, [string]$Path)
    # 过滤空值并展平数组属性，避免 Export-Csv 绑定 $null 报错或写出 "System.Object[]"
    $clean = @($Data | Where-Object { $_ } | ForEach-Object {
        $row = $_
        $needsClone = $false
        foreach ($prop in $row.PSObject.Properties) {
            if ($null -ne $prop.Value -and -not ($prop.Value -is [string]) -and ($prop.Value -is [System.Collections.IEnumerable])) {
                $needsClone = $true; break
            }
        }
        if (-not $needsClone) { return $row }
        $flat = [ordered]@{}
        foreach ($prop in $row.PSObject.Properties) {
            $val = $prop.Value
            if ($null -ne $val -and -not ($val -is [string]) -and ($val -is [System.Collections.IEnumerable])) {
                $flat[$prop.Name] = (@($val | Where-Object { $null -ne $_ -and [string]$_ -ne '' }) -join '; ')
            } else {
                $flat[$prop.Name] = $val
            }
        }
        [pscustomobject]$flat
    })
    if ($clean.Count -gt 0) {
        $clean | Export-Csv -Path $Path -NoTypeInformation -Encoding UTF8
        Write-Host ("  -> 明细已保存: {0}" -f $Path)
    } else {
        Write-Host '  -> 无记录'
    }
}

function Show-QueuedProgress {
    # 把后台作业发来的进度消息写到控制台（后台作业里的 Write-Host 不会进入主线程日志）
    param($Queue)
    if (-not $Queue) { return }
    $m = $null
    while ($Queue.TryDequeue([ref]$m)) {
        if ($m -is [string]) { Write-Host $m }
        elseif ($m -and $m.text) { Write-Host $m.text }
    }
}

function Get-ComponentRows {
    param([object[]]$RuntimeRows, [string]$CatalogPath, [int]$MaxParallel = 4, [hashtable]$PublisherVersions = @{})
    $components = @()

    # 信息性行：这些组件的更新随 Windows 更新分发（第 3 部分已按本机适用性检索）
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    if ($cv) {
        $components += [pscustomobject]@{
            Component     = 'Windows 操作系统'
            LocalVersion  = ('{0} {1} (内部版本 {2}.{3})' -f $cv.ProductName, $cv.DisplayVersion, $cv.CurrentBuildNumber, $cv.UBR)
            LatestVersion = '-'
            Status        = '随 Windows 更新'
            Note          = '第 3 部分按本机版本检索适用更新'
        }
    }
    $ps5 = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\PowerShell\3\PowerShellEngine' -ErrorAction SilentlyContinue).PowerShellVersion
    if ($ps5) {
        $components += [pscustomobject]@{
            Component     = 'Windows PowerShell (5.x)'
            LocalVersion  = $ps5
            LatestVersion = '-'
            Status        = '随 Windows 更新'
            Note          = '更新包含在系统累积更新中（见第 3 部分）'
        }
    }
    $ndp = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -ErrorAction SilentlyContinue
    if ($ndp -and $ndp.Release) {
        $rel = [int]$ndp.Release
        $fwName = if ($rel -ge 533320) { '4.8.1' } elseif ($rel -ge 528040) { '4.8' } elseif ($rel -ge 461808) { '4.7.2' } elseif ($rel -ge 461008) { '4.7.1' } else { '4.7 或更早' }
        $components += [pscustomobject]@{
            Component     = '.NET Framework'
            LocalVersion  = ('{0} (Release {1})' -f $fwName, $rel)
            LatestVersion = '-'
            Status        = '随 Windows 更新'
            Note          = ''
        }
    }

    # 探测清单：只收集本机已安装组件的（显示名 / 本地版本 / winget ID），目录查询最后统一并发执行
    $probes = @()

    # PowerShell 7：只在已安装时才检查（未安装仅提示，不产生"更新"记录）
    $ps7 = $null
    foreach ($k in (Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\PowerShellCore\InstalledVersions' -ErrorAction SilentlyContinue)) {
        $p = Get-ItemProperty -Path $k.PSPath -ErrorAction SilentlyContinue
        if ($p -and $p.SemanticVersion) { $ps7 = [string]$p.SemanticVersion; break }
    }
    if ($ps7 -match '^7\.\d+\.\d+(?:\.\d+)?$') {
        $probes += @{ Display = 'PowerShell 7 (pwsh)'; Local = $ps7; Id = 'Microsoft.PowerShell' }
    }

    # Microsoft Edge
    $edge = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Edge\BLBeacon' -ErrorAction SilentlyContinue).version
    if (-not $edge) { $edge = (Get-ItemProperty 'HKCU:\SOFTWARE\Microsoft\Edge\BLBeacon' -ErrorAction SilentlyContinue).version }
    if ($edge) { $probes += @{ Display = 'Microsoft Edge'; Local = $edge; Id = 'Microsoft.Edge' } }

    # 目录版本：本地缓存（12 小时）+ 最多 MaxParallel 路 winget show 并发查询
    $ids = @($probes | ForEach-Object { $_.Id } | Where-Object { $_ } | Sort-Object -Unique)
    if ($ids.Count -gt 0) {
        Write-Host ('  核对 {0} 个组件的发布版本和 WinGet 安装包...' -f $ids.Count)
        $cats = Get-CachedCatalogVersions -Ids $ids -CachePath $CatalogPath -MaxParallel $MaxParallel
    } else {
        $cats = @{}
    }
    $officialApps = @{'Microsoft.PowerShell'='PowerShell 7';'Microsoft.Edge'='Microsoft Edge'}
    $unqueriedApps = @(foreach ($id in $ids) {
        if ($officialApps.ContainsKey($id) -and (-not $PublisherVersions -or -not $PublisherVersions[$officialApps[$id]])) {
            [pscustomobject]@{ DisplayName = $officialApps[$id] }
        }
    })
    $componentVersions = @{}
    if ($unqueriedApps.Count -gt 0) {
        $componentVersions = Invoke-AppDbRefresh -PublisherOnly -Installed $unqueriedApps -MaxParallel $MaxParallel
    }
    foreach ($p in $probes) {
        $catalogVersion = [string]$cats[$p.Id]
        $latest = if ($officialApps.ContainsKey($p.Id)) {
                $appName = $officialApps[$p.Id]
                if ($PublisherVersions -and $PublisherVersions[$appName]) { [string]$PublisherVersions[$appName] }
                else { [string]$componentVersions[$appName] }
            }
        if (-not $latest) {
            $row = New-ComponentRow -Name $p.Display -Local $p.Local -Note "官网版本待核实。WinGet 目录：$catalogVersion"
            $row.Status = '官网待核实'
        } else {
            $row = New-ComponentRow -Name $p.Display -Local $p.Local -Latest $latest -Note '已核对发布方版本'
            if ($row.Status -eq '有新版本' -and (Compare-Version -A $catalogVersion -B $latest) -eq 0) {
                $row | Add-Member -NotePropertyName InstallVersion -NotePropertyValue $catalogVersion
                $row.Note = '官网与安装目录一致 · winget: ' + $p.Id
            } elseif ($row.Status -eq '有新版本') {
                $row.Note = "官网已发布 $latest，等待 WinGet 提供同版本。"
            }
        }
        $components += $row
    }
    if (-not $PSBoundParameters.ContainsKey('RuntimeRows')) { $RuntimeRows = @(Get-USRuntimeResourceRows) }
    foreach ($runtime in $RuntimeRows) {
        $component = New-ComponentRow -Name $runtime.Name -Local $runtime.CurrentVersion -Latest $runtime.AvailableVersion -Note $runtime.Note
        $component.Status = if ($runtime.CanUpdate) { '有新版本' } else { $runtime.Status }
        $component | Add-Member -NotePropertyMembers @{ ResourceId=$runtime.Id; ResourcePackageId=$runtime.PackageId }
        $components += $component
    }
    return ,$components
}

# Windows 更新后台作业：搜索 +（-Install 且管理员时）安装，全程在本作业线程内操作 COM 对象。
# 进度通过 $Queue 回传主线程（作业线程的 Write-Host 不进主日志）。
$wuJobBody = {
    param($State, $Queue, $DoInstall, $IsAdmin, $NoFallback, $MaxDlBytes)
    try {
        $State.State = 'searching'
        $sw = Invoke-WindowsUpdateScan
        $State.Rows = @($sw.Rows)
        if ($DoInstall) {
            if (-not $IsAdmin) {
                $Queue.Enqueue(@{ kind = 'log'; text = '[提示] 未以管理员身份运行，跳过 Windows 更新安装。' })
            } elseif ($State.Rows.Count -gt 0) {
                $State.State = 'installing'
                $r = Install-WindowsUpdatesFromResult -Session $sw.Session -SearchResult $sw.SearchResult -Queue $Queue -NoManualDriverFallback:$NoFallback -MaxAutoDownloadBytes $MaxDlBytes
                $State.InstallRan = $true
                if ($r.HadErrors) { $State.HadErrors = $true }
            }
        }
        $sysInfo = New-Object -ComObject Microsoft.Update.SystemInfo
        $State.NeedReboot = [bool]$sysInfo.RebootRequired
        $State.State = 'done'
    } catch {
        $State.HadErrors = $true
        $State.Error = $_.Exception.Message
        try { $Queue.Enqueue(@{ kind = 'log'; text = ('[错误] Windows 更新检查失败: ' + $_.Exception.Message) }) } catch { }
        $State.State = 'done'
    }
}

function Get-UpdateStatus {
    param([string]$Local, [string]$Latest)
    if (-not $Latest) { return '仓库查询失败' }
    if (-not $Local)  { return '未检测到本地版本' }
    try {
        $lv = [version]$Local
        $gv = [version]$Latest
        if ($gv -gt $lv) { return '有新版本' }
        if ($gv -lt $lv) { return '本地版本较新' }
        return '已是最新'
    } catch {
        if ($Local.Trim() -eq $Latest.Trim()) { return '已是最新' }
        return '版本不一致(请人工核对)'
    }
}

function New-ComponentRow {
    param([string]$Name, [string]$Local, [string]$Latest, [string]$Note = '')
    [pscustomobject]@{
        Component     = $Name
        LocalVersion  = $(if ($Local) { $Local } else { '未安装' })
        LatestVersion = $(if ($Latest) { $Latest } else { '-' })
        Status        = $(Get-UpdateStatus -Local $Local -Latest $Latest)
        Note          = $Note
    }
}

function Show-UpdateToast {
    # 桌面通知（Windows 通知中心），点击可打开报告文件夹。任何失败都静默忽略。
    param([string]$Title, [string]$Body, [string]$LaunchPath)
    try {
        $t = $Title -replace '&', '&amp;' -replace '<', '&lt;' -replace '>', '&gt;'
        $b = $Body  -replace '&', '&amp;' -replace '<', '&lt;' -replace '>', '&gt;'
        $launch = ''
        if ($LaunchPath) {
            try { $launch = ' activationType="protocol" launch="' + ([uri]$LaunchPath).AbsoluteUri + '"' } catch { }
        }
        $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom, ContentType = WindowsRuntime]
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $xml.LoadXml(('<toast' + $launch + '><visual><binding template="ToastGeneric"><text>' + $t + '</text><text>' + $b + '</text></binding></visual></toast>'))
        $toast = New-Object Windows.UI.Notifications.ToastNotification($xml)
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show($toast)
    } catch { }
}

# ---------------- 主流程 ----------------
try {
    Write-Section ("每日更新扫描  {0}  |  管理员: {1}  |  用户: {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $isAdmin, $env:USERNAME)

    # Windows 更新搜索 / 安装放入后台作业，与第 1/2/4/5 部分并行执行（第 3 部分再汇总）。
    # 搜索通常是最耗时的一步（联网 1~5 分钟），先启动它，主线程同时去做注册表 / winget 检查。
    $wuState = $null; $wuQueue = $null; $wuPipe = $null; $wuHandle = $null; $wuStart = $null
    $wuPreWaitTimedOut = $false
    if (-not $SkipWindowsUpdate) {
        $wuState = [hashtable]::Synchronized(@{ State = 'starting'; Rows = @(); HadErrors = $false; NeedReboot = $false; InstallRan = $false; Error = '' })
        $wuQueue = New-Object System.Collections.Concurrent.ConcurrentQueue[object]
        $wuIss = [initialsessionstate]::CreateDefault()
        $wuIss.ImportPSModule($sharedModule)
        $wp = [powershell]::Create($wuIss)
        [void]$wp.AddScript($wuJobBody).AddArgument($wuState).AddArgument($wuQueue).AddArgument([bool]$Install).AddArgument([bool]$isAdmin).AddArgument([bool]$NoManualDriverFallback).AddArgument([int64]$wuMaxDlBytes)
        $wuHandle = $wp.BeginInvoke()
        $wuPipe   = $wp
        $wuStart  = Get-Date
    }

    # ---------------- 0. 本机电脑配置画像（硬件 + OEM 更新通道） ----------------
    Write-Section '[0/6] 本机电脑配置检测'
    $systemProfile = $null
    try {
        $systemProfile = Get-USSystemProfile -SkipDrivers
        Write-Host (Format-USSystemProfileText -Profile $systemProfile)
    } catch {
        Write-Host ('[提示] 本机配置检测异常: ' + $_.Exception.Message) -ForegroundColor DarkYellow
    }

    # ---------------- 1. 已安装软件清单 ----------------
    Write-Section '[1/6] 已安装软件清单（注册表 + Store + 便携）'
    # 与图形界面共用模块枚举：4 个注册表视图 + Store 包 + 便携目录候选。
    # 保留同名但版本、架构或安装范围不同的条目，不按 DisplayName 去重。
    $swRaw = @(Get-USInstalledSoftware -IncludePathTools)
    $software =
        $swRaw |
        Sort-Object DisplayName |
        Select-Object @{n='Name';e={$_.DisplayName}},
                      @{n='Version';e={$_.DisplayVersion}},
                      @{n='Publisher';e={$_.Publisher}},
                      @{n='InstallDate';e={$_.InstallDate}},
                      @{n='SizeMB';e={ if ($_.EstimatedSize) { [math]::Round($_.EstimatedSize / 1024, 1) } }},
                      @{n='Kind';e={$_.USKind}},
                      @{n='Source';e={$_.USSource}},
                      @{n='PackageName';e={$_.USPackageName}}
    $softwareCount = @($software).Count
    # USKind 实际取值：应用 / 系统组件（注册表与 Store），便携候选另有 独立软件 / 第三方安装包 / 组件目录
    $kindApp  = @($software | Where-Object { $_.Kind -eq '应用' }).Count
    $kindComp = @($software | Where-Object { $_.Kind -eq '系统组件' }).Count
    $kindPort = @($software | Where-Object { $_.Kind -in @('独立软件','第三方安装包','组件目录') }).Count
    Write-Host ("共发现 {0} 个已安装项（应用 {1} / 便携 {2} / 系统组件 {3}）" -f $softwareCount, $kindApp, $kindPort, $kindComp)
    Export-SafeCsv $software $softwareCsv

    # ---------------- 安装前安全网：系统还原点 ----------------
    if ($Install -and $autoRestore) {
        if ($isAdmin) {
            try {
                Write-Section '[安全网] 创建系统还原点（自动安装前）'
                Checkpoint-Computer -Description 'UpdateScan 自动安装前' -RestorePointType MODIFY_SETTINGS -ErrorAction Stop
                Write-Host '已创建系统还原点（回滚入口：系统属性 > 系统保护 > 系统还原）。' -ForegroundColor Green
                Write-USActivity -Action '创建系统还原点'
            } catch {
                # 当日已有还原点 / 系统还原被禁用等情况：不阻断安装
                Write-Host ('[提示] 未创建系统还原点: {0}（不阻断安装）' -f $_.Exception.Message) -ForegroundColor DarkYellow
            }
        } else {
            Write-Host '[提示] 未以管理员运行，跳过系统还原点（仅影响自动安装）。' -ForegroundColor DarkGray
        }
    }

    # ---------------- 2. 可升级应用（winget） ----------------
    if ($SkipWinget) {
        Write-Section '[2/6] 可升级应用检查（已跳过）'
    } else {
        Write-Section '[2/6] 可升级应用检查（winget + 内置版本库）'
        try {
            # 对齐 GUI 并行架构：后台异步启动 WinGet 查询，与 8 路官网 HTTP 查询同时并行执行
            $wingetPipe = $null
            $wingetHandle = $null
            $wingetUpdates = @()
            $storeScan = $null
            try {
                $wingetPipe = New-UpdateScanPowerShell
                [void]$wingetPipe.AddScript({
                    $rows = Get-WingetUpgradeList
                    @{ Rows = $rows; Store = (Get-USLastStoreScan) }
                })
                $wingetHandle = $wingetPipe.BeginInvoke()
            } catch {
                $wingetPipe = $null
            }

            $publisherVersions = @{}
            $publisherRefreshStatus = $null
            try {
                # 官网查询属于轻量只读 HTTP 请求，默认提高到至少 8 路并发以显著缩短扫描耗时
                $publisherMaxParallel = [Math]::Max($MaxParallel, 8)
                $publisherVersions = Invoke-AppDbRefresh -PublisherOnly -MaxParallel $publisherMaxParallel -Installed $swRaw `
                    -StatusRef ([ref]$publisherRefreshStatus)
            } catch {
                $publisherRefreshStatus = [pscustomobject]@{
                    Ok = $false; Requested = 1; Succeeded = 0; Failed = 1
                    FailedNames = @(); Error = $_.Exception.Message
                }
            }

            if ($wingetPipe -and $wingetHandle) {
                try {
                    $wgRes = $wingetPipe.EndInvoke($wingetHandle) | Select-Object -First 1
                    $wingetUpdates = $wgRes.Rows
                    $storeScan = $wgRes.Store
                } finally {
                    try { $wingetPipe.Dispose() } catch { }
                }
            } else {
                # 注意：Get-WingetUpgradeList 内部已用 , 包裹返回，这里不能再加 @()，否则双重包装
                $wingetUpdates = Get-WingetUpgradeList
                $storeScan = Get-USLastStoreScan
            }
            if ($storeScan) {
                Write-Host ("  Microsoft Store · {0} · {1} 项 {2}" -f $storeScan.Status,$storeScan.Count,$storeScan.Detail)
            }
            $otherManagers = @(Get-USPackageManagerUpgradeList)
            $wingetUpdates = @($wingetUpdates) + @($otherManagers | Where-Object {
                $other = $_
                -not @($wingetUpdates | Where-Object { (Get-USUpdateNameKey ([string]$_.Name)) -eq (Get-USUpdateNameKey ([string]$other.Name)) }).Count
            })
            if ($publisherRefreshStatus) {
                $publisherQueryCount = [int]$publisherRefreshStatus.Requested
                $publisherQueryFailures = [int]$publisherRefreshStatus.Failed
                $pkgChangedNames = if ($publisherRefreshStatus.PSObject.Properties['PackageChangedNames']) {
                    @($publisherRefreshStatus.PackageChangedNames | Where-Object { $_ })
                } else { @() }
                if ($pkgChangedNames.Count -gt 0) {
                    Write-Host ("  [提示] 官网安装包已变更（待复核，不计为错误）: {0}" -f ($pkgChangedNames -join '、')) -ForegroundColor DarkYellow
                }
                if (-not [bool]$publisherRefreshStatus.Ok) {
                    $script:HadErrors = $true
                    if ($publisherQueryFailures -le 0) { $publisherQueryFailures = 1 }
                    $publisherQueryCount = [Math]::Max($publisherQueryCount, $publisherQueryFailures)
                    $failedPublisherNames = @($publisherRefreshStatus.FailedNames | Where-Object { $_ } | Select-Object -First 5)
                    $publisherFailureDetail = @(
                        [string]$publisherRefreshStatus.Error
                        $(if ($failedPublisherNames.Count -gt 0) { '失败项: ' + ($failedPublisherNames -join '、') } else { '' })
                    ) | Where-Object { $_ }
                    Write-Host ("  [错误] 官网实时查询失败 {0}/{1} 项{2}" -f
                        $publisherQueryFailures, $publisherQueryCount,
                        $(if ($publisherFailureDetail.Count -gt 0) { '（' + ($publisherFailureDetail -join '；') + '）' } else { '' })) -ForegroundColor Red
                }
            }
            $domesticUpdates = @()
            try {
                # 只叠加本次实时成功的官网结果，不回退到 24 小时缓存。
                $domesticUpdates = @(Get-DomesticUpgrades -PublisherVersions $publisherVersions -Installed $swRaw)
            } catch {
                $script:HadErrors = $true
                $publisherQueryFailures = [Math]::Max(1, $publisherQueryFailures)
                $publisherQueryCount = [Math]::Max($publisherQueryCount, $publisherQueryFailures)
                Write-Host ('  [错误] 官网版本匹配失败：' + $_.Exception.Message) -ForegroundColor Red
            }
            $steam = Get-USSteamScan -Installed $swRaw
            if ($steam.Queried -and -not $steam.Latest) {
                $script:HadErrors = $true
                Write-Warning '未能从 Valve 核实 Steam 客户端版本。'
            }
            $resources = Get-USAppResourceScan -SteamScan $steam -Installed $swRaw -CatalogRows $wingetUpdates -SkipRuntimeResources:$SkipComponents
            foreach ($issue in $resources.Errors) {
                $script:HadErrors = $true
                Write-Warning $issue
            }
            if ($resources.Rows.Count -gt 0) {
                $resourceCsv = Join-Path $runDir 'AppResources.csv'
                $resources.Rows | Export-Csv -LiteralPath $resourceCsv -NoTypeInformation -Encoding UTF8
                Write-Host ('  应用资源检查 {0} 项 · {1}' -f $resources.Rows.Count, $resourceCsv)
            }
            $appUpdates = @(Get-USMergedUpdates -WingetList $wingetUpdates -DomesticList $domesticUpdates -PublisherVersions $publisherVersions -SteamScan $steam -ResourceScan $resources)
            if (-not ($appUpdates | Where-Object { $_.Name -eq 'Google Chrome' -or $_.WingetId -eq 'Google.Chrome' })) {
                $appUpdates += @(Get-USChromeRolloutUpdate -Installed $swRaw -PublisherVersions $publisherVersions)
            }
            try {
                $coverage = Get-USUpdateCoverage -Installed $swRaw -PublisherVersions $publisherVersions -SteamScan $steam
                $coveragePath = Join-Path $runDir 'PublisherCoverage.csv'
                $coverage.Rows | Select-Object Name,LocalVersion,OnlineVersion,Status,InstallSource,PublisherUrl,VersionSourceUrl,Note |
                    Export-Csv -LiteralPath $coveragePath -NoTypeInformation -Encoding UTF8 -ErrorAction Stop
                Write-Host ('  官网覆盖明细: ' + $coveragePath)
            } catch {
                $script:HadErrors = $true
                Write-Warning ('无法生成官网覆盖明细：' + $_.Exception.Message)
            }
            @($appUpdates) | ForEach-Object {
                $_.Excluded = if ($_.Excluded -eq '是' -or (Test-Excluded $_) -or
                    (Test-UpdateScanExcluded -Name '' -Id ([string]$_.WingetId) -Tokens $excludeList)) { '是' } else { '否' }
            }
            $appCount      = @($appUpdates).Count
            $excludedCount = @($appUpdates | Where-Object { $_.Excluded -eq '是' }).Count
            $autoSkipped   = @($appUpdates | Where-Object { $_.Id -and $skipMap.ContainsKey($_.Id) }).Count
            # 待升级数按「排除 ∪ 自动跳过」的并集扣减：同一包既被排除又在跳过列表时只扣一次
            $protectedIds = @(
                @($appUpdates | Where-Object { $_.Excluded -eq '是' -and $_.Id } | ForEach-Object { $_.Id }) +
                @($appUpdates | Where-Object { $_.Id -and $skipMap.ContainsKey($_.Id) } | ForEach-Object { $_.Id }) |
                Where-Object { $_ } | Sort-Object -Unique)
            $appPending = [Math]::Max(0, $appCount - @($protectedIds).Count)
            $autoCount = @($appUpdates | Where-Object { $_.Action -eq '自动升级' -and $_.Excluded -ne '是' -and -not ($_.Id -and $skipMap.ContainsKey($_.Id)) }).Count
            $directCount = @($appUpdates | Where-Object { $_.Action -eq '自动安装' -and $_.Excluded -ne '是' -and -not ($_.Id -and $skipMap.ContainsKey($_.Id)) }).Count
            $storeCount = @($appUpdates | Where-Object { $_.Action -eq '商店更新' -and $_.Excluded -ne '是' -and -not ($_.Id -and $skipMap.ContainsKey($_.Id)) }).Count
            $manualCount = @($appUpdates | Where-Object { $_.Action -in @('官网待核实','等待自动更新','交互安装') -and $_.Excluded -ne '是' }).Count
            $steamCount = @($appUpdates | Where-Object { $_.Action -eq 'Steam 更新' -and $_.Excluded -ne '是' -and -not $skipMap.ContainsKey($_.Id) }).Count
            $resourceCount = @($appUpdates | Where-Object { $_.Action -eq '资源更新' -and $_.Excluded -ne '是' -and -not $skipMap.ContainsKey($_.Id) }).Count
            Write-Host ("共发现 {0} 个更新候选（WinGet {1} / 原厂安装 {2} / 等待或需交互 {3} / 商店 {4} / Steam {5} / 资源 {6}），其中 {7} 个按设置排除" -f $appCount, $autoCount, $directCount, $manualCount, $storeCount, $steamCount, $resourceCount, $excludedCount)
            if ($excludedCount -gt 0) {
                Write-Host ("  排除关键词: {0}" -f ($excludeList -join '、'))
            }
            if ($appCount -gt 0) {
                @($appUpdates) | Select-Object @{n='Name';e={ $n = if ($_.Name -and $_.Name.Length -gt 38) { $_.Name.Substring(0, 38) + '…' } else { $_.Name }; if ($_.Excluded -eq '是') { $n + ' [已排除]' } else { $n } }},
                                              @{n='Current';e={$_.CurrentVersion}},
                                              @{n='Available';e={if ($_.AvailableVersion) { $_.AvailableVersion } elseif ($_.CatalogVersion) { "$($_.CatalogVersion)（目录）" }}},
                                              @{n='Source';e={$_.Source}},
                                              @{n='Action';e={$_.Action}} |
                    Format-Table -AutoSize | Out-String -Width 200 | Write-Host
                # 手动项必须给出可点的入口，否则「报了更新却装不上」依旧无解
                $manualItems = @($appUpdates | Where-Object { $_.Action -in @('手动下载', '原渠道更新', '交互安装') -and $_.Url })
                if ($manualItems.Count -gt 0) {
                    Write-Host '  需交互确认或通过原渠道更新的官方入口：'
                    foreach ($m in $manualItems) { Write-Host ('    {0,-22} {1}' -f $m.Name, $m.Url) -ForegroundColor DarkCyan }
                }
                # 国产软件大多启动即自查更新：给出「打开软件」比只给网址更快落地
                $launchItems = @($appUpdates | Where-Object { $_.Action -in @('手动下载', '原渠道更新', '交互安装') -and $_.Launch })
                if ($launchItems.Count -gt 0) {
                    Write-Host '  或直接启动软件触发其内置更新器（图形界面右键可一键启动）：'
                    foreach ($m in $launchItems) { Write-Host ('    {0,-22} {1}' -f $m.Name, $m.Launch) -ForegroundColor DarkGray }
                }
                Write-Host '  （完整名称与 ID 见 AppUpdates.csv）'
            }
            Export-SafeCsv $appUpdates $appUpdCsv

            # 可选：交互式勾选（-Interactive）或全自动升级（-Install）
            $installCandidates = @($appUpdates)
            $runAppInstall = [bool]$Install
            if ($Interactive -and -not $Install -and ($autoCount + $directCount + $storeCount) -gt 0) {
                $selectableApps = @($appUpdates | Where-Object {
                    $_.Excluded -ne '是' -and
                    $_.Action -in @('自动升级', '自动安装', '商店更新') -and
                    -not ($_.Id -and $skipMap.ContainsKey([string]$_.Id))
                })
                if ($selectableApps.Count -gt 0) {
                    Write-Host ''
                    Write-Host '================  可更新选项（交互勾选）  ================' -ForegroundColor Cyan
                    for ($idx = 0; $idx -lt $selectableApps.Count; $idx++) {
                        $it = $selectableApps[$idx]
                        $avail = if ($it.AvailableVersion) { $it.AvailableVersion } else { $it.CatalogVersion }
                        Write-Host ('  [{0,2}] [推荐] {1,-30} {2} -> {3}  ({4})' -f ($idx + 1), $it.Name, $it.CurrentVersion, $avail, $it.Action)
                    }
                    Write-Host '----------------------------------------------------------'
                    Write-Host '请输入要更新的编号（如 1,3 或 1-3），输入 A 更新全部推荐项，直接回车或输入 Q 仅生成报告：' -ForegroundColor Yellow
                    $selInput = ''
                    try { $selInput = (Read-Host '选择').Trim() } catch { $selInput = '' }
                    if ($selInput -match '^(?i)(a|all)$') {
                        $installCandidates = @($selectableApps)
                        $runAppInstall = $true
                    } elseif ($selInput -and $selInput -notmatch '^(?i)(q|quit|n|no|0)$') {
                        $pickedIdx = New-Object System.Collections.Generic.HashSet[int]
                        foreach ($tok in ($selInput -split '[,\s，;；]+')) {
                            if ($tok -match '^(\d+)-(\d+)$') {
                                $s = [int]$Matches[1]; $e = [int]$Matches[2]
                                if ($s -gt $e) { $tmp = $s; $s = $e; $e = $tmp }
                                for ($n = $s; $n -le $e; $n++) {
                                    if ($n -ge 1 -and $n -le $selectableApps.Count) { [void]$pickedIdx.Add($n - 1) }
                                }
                            } elseif ($tok -match '^\d+$') {
                                $n = [int]$tok
                                if ($n -ge 1 -and $n -le $selectableApps.Count) { [void]$pickedIdx.Add($n - 1) }
                            }
                        }
                        if ($pickedIdx.Count -gt 0) {
                            $installCandidates = @($pickedIdx | Sort-Object | ForEach-Object { $selectableApps[$_] })
                            $runAppInstall = $true
                            Write-Host ('已勾选 {0} 项准备更新。' -f $installCandidates.Count) -ForegroundColor Green
                        } else {
                            Write-Host '未匹配到有效编号，本次跳过安装。' -ForegroundColor DarkYellow
                        }
                    } else {
                        Write-Host '已跳过安装，仅保存扫描报告。' -ForegroundColor DarkGray
                    }
                }
            }

            if ($runAppInstall -and $installCandidates.Count -gt 0) {
                Write-Host ''
                # Windows/驱动与应用安装必须串行。这里只等待前面已启动的 WU 后台
                # 搜索/安装完成，搜索仍与软件清单、winget 检查并行，不损失主要性能。
                if ($wuPipe -and $wuState -and $wuState.State -ne 'done') {
                    Write-Host '等待 Windows/驱动更新安装收尾，再开始应用安装（避免 MSI/服务安装锁冲突）...' -ForegroundColor Cyan
                    $wuSearchGateDeadline = $wuStart.AddMinutes(12)
                    $wuInstallGateDeadline = $wuStart.AddMinutes(90)
                    while ($wuState.State -ne 'done') {
                        Show-QueuedProgress -Queue $wuQueue
                        $gateExpired = if ($wuState.State -eq 'installing') {
                            (Get-Date) -gt $wuInstallGateDeadline
                        } else {
                            (Get-Date) -gt $wuSearchGateDeadline
                        }
                        if ($gateExpired) {
                            try { $wuPipe.Stop() } catch { }
                            $wuState.HadErrors = $true
                            if ($wuState.State -eq 'installing') {
                                $wuState.Error = 'Windows/驱动安装超过 90 分钟，后台作业终止未确认'
                                $appBlockedReason = 'Windows/驱动安装超时且终止未确认，应用安装未开始'
                            } else {
                                $wuState.Error = 'Windows 更新搜索超过 12 分钟'
                                $appBlockedReason = 'Windows 更新搜索超时，应用安装未开始'
                            }
                            $wuState.State = 'done'
                            $wuPreWaitTimedOut = $true
                            $appInstallBlocked = $true
                            Write-Host ('[超时] {0}；为防安装锁冲突，应用安装不启动。' -f $wuState.Error) -ForegroundColor Yellow
                            break
                        }
                        Start-Sleep -Seconds 2
                    }
                    Show-QueuedProgress -Queue $wuQueue
                    if ($wuState.HadErrors -or $wuPreWaitTimedOut) {
                        $script:HadErrors = $true
                        $appInstallBlocked = $true
                        if (-not $appBlockedReason) {
                            $appBlockedReason = 'Windows/驱动阶段未成功完成，应用安装未开始'
                        }
                    }
                }
                if ($appInstallBlocked) {
                    $blockedCandidates = @($appUpdates | Where-Object {
                        $_.Excluded -ne '是' -and
                        $_.Action -in @('自动升级', '自动安装') -and
                        -not ($_.Id -and $skipMap.ContainsKey([string]$_.Id))
                    })
                    $appBlockedCount = $blockedCandidates.Count
                    foreach ($blockedApp in $blockedCandidates) {
                        $appResults += [pscustomobject]@{
                            Name=$blockedApp.Name; Id=$blockedApp.Id; Ok=$false; ExitCode=-1
                            Blocked=$true; TerminationUnconfirmed=$false; RemainingProcessIds=@()
                            Note=('未开始安装：' + $appBlockedReason)
                        }
                    }
                    Export-SafeCsv $appResults $appInstCsv
                    Write-Host ('[阻断] {0}；剩余 {1} 个应用均未开始安装。' -f $appBlockedReason, $appBlockedCount) -ForegroundColor Red
                } else {
                    if (-not $isAdmin) {
                        Write-Host '[提示] 未以管理员运行：用户级安装器可正常升级，系统级安装器可能失败。' -ForegroundColor Yellow
                    }
                    if ($excludedCount -gt 0) { Write-Host ("（{0} 个排除项保持不变）" -f $excludedCount) }
                    if ($manualCount -gt 0) { Write-Host ("（{0} 项等待自动渠道或需原厂窗口确认，见明细）" -f $manualCount) -ForegroundColor DarkYellow }
                    Write-Host ("开始串行升级 {0} 个应用..." -f ($autoCount + $directCount + $storeCount))

                $upgradeBlock = {
                    param([string]$Id, [string]$Name, [string]$TargetVersion, [bool]$PublisherCatalogMatch, [string]$InstallVersion)
                    $wargs = @('upgrade', '--id', $Id, '--exact',
                               '--accept-package-agreements', '--accept-source-agreements',
                               '--disable-interactivity')
                    if ($PublisherCatalogMatch) {
                        if (-not $InstallVersion) { $InstallVersion = $TargetVersion }
                        $wargs += @('--source', 'winget', '--version', $InstallVersion, '--silent')
                    }
                    $first = Invoke-WingetWithTimeout -Arguments $wargs -TimeoutSec 1500
                    $r = $first
                    $retryUsed = $false
                    if (-not $r.Ok -and -not $r.TimedOut -and (Test-USTransientWingetCode -Code ([string]$r.ExitCode))) {
                        Start-Sleep -Seconds 3
                        $retryUsed = $true
                        $r = Invoke-WingetWithTimeout -Arguments $wargs -TimeoutSec 1500
                    }
                    $actualVersion = $null
                    $verified = $false
                    if (-not [bool]$r.TerminationUnconfirmed) {
                        try { $actualVersion = Get-USInstalledWingetVersion -Id $Id } catch { }
                        if ($TargetVersion -and $actualVersion) {
                            $cmp = Compare-Version -A ([string]$actualVersion) -B ([string]$TargetVersion)
                            $verified = ($null -ne $cmp -and $cmp -ge 0)
                        }
                    }
                    $output = @($r.Output) + @($r.Error)
                    $tail = (@($output) | Where-Object { $_ } | Select-Object -Last 2) -join ' '
                    if ($tail) { $tail = $tail.Trim() }
                    $failedUrls = @()
                    $outputText = @($output) -join "`n"
                    foreach ($urlMatch in [regex]::Matches($outputText, '(?im)^\s*(?:正在下载|Downloading)\s+(https://[^\s<>"'']+)')) {
                        $failedUrl = ([string]$urlMatch.Groups[1].Value).TrimEnd('.', ',', ';', ':', ')', ']', '}')
                        if ($failedUrl -and -not ($failedUrls -contains $failedUrl)) { $failedUrls += $failedUrl }
                    }
                    $code = if ($r.TimedOut) { -99 } else { [int]$r.ExitCode }
                    $ok = $verified -and -not [bool]$r.TerminationUnconfirmed
                    $note = $tail
                    if ($r.TimedOut) {
                        $note = ('安装超过 30 分钟，进程树' + $(if ($r.TerminationUnconfirmed) { '终止未确认' } else { '已终止' }) + '；' + $note)
                    }
                    if ($verified -and -not [bool]$r.TerminationUnconfirmed) {
                        $note = ('版本回验通过：' + $actualVersion + '；' + $note)
                    } elseif (-not [bool]$r.TerminationUnconfirmed) {
                        $note = ('版本回验未达到 ' + $TargetVersion + $(if ($actualVersion) { '（当前 ' + $actualVersion + '）' } else { '（读不到版本）' }) + '；' + $note)
                    }
                    [pscustomobject]@{
                        Name=$Name; Id=$Id; Ok=[bool]$ok; ExitCode=$code
                        InitialExitCode=[int]$first.ExitCode; RetryUsed=$retryUsed
                        Verified=$verified; ActualVersion=$actualVersion
                        ProcessTreeStopped=$r.ProcessTreeStopped
                        TerminationUnconfirmed=[bool]$r.TerminationUnconfirmed
                        RemainingProcessIds=@($r.RemainingProcessIds); FailedUrls=@($failedUrls); Note=$note
                    }
                }

                $iss  = [initialsessionstate]::CreateDefault()
                $iss.ImportPSModule($sharedModule)
                # 应用安装串行：winget 经常调用 MSI/EXE，并发会争抢全局安装锁。
                $pool = [runspacefactory]::CreateRunspacePool(1, 1, $iss, $Host)
                $pool.Open()

                $appResults = @()
                $wingetQueue = New-Object System.Collections.Generic.List[object]
                foreach ($pkg in @($installCandidates | Where-Object { $_.Excluded -ne '是' -and $_.Action -eq '自动升级' })) {
                    if (-not $pkg.Id -or $pkg.Id -match '[\s]' -or $pkg.Id -like 'domestic:*') { continue }
                    if ($skipMap.ContainsKey($pkg.Id)) {
                        Write-Host ("  [自动跳过] {0}（{1}，至 {2}）" -f $pkg.Name, $skipMap[$pkg.Id].Reason, $skipMap[$pkg.Id].Exp) -ForegroundColor DarkYellow
                        continue
                    }
                    $wingetQueue.Add($pkg)
                }

                $jobs = @()
                $nextWingetJobIndex = 0
                $total = $wingetQueue.Count
                # 只启动当前一个 winget 作业。上一项完成并确认进程树终止后才提交下一项，
                # 这样 TerminationUnconfirmed 出现时队列里不会已有安装器偷偷开始。
                while ($nextWingetJobIndex -lt $total -or @($jobs | Where-Object { -not $_.Done }).Count -gt 0) {
                    if (-not $appInstallBlocked -and
                        $nextWingetJobIndex -lt $total -and
                        @($jobs | Where-Object { -not $_.Done }).Count -eq 0) {
                        $pkg = $wingetQueue[$nextWingetJobIndex]
                        $nextWingetJobIndex++
                        $installRan = $true
                        $ps = [powershell]::Create()
                        $ps.RunspacePool = $pool
                        [void]$ps.AddScript($upgradeBlock).AddArgument($pkg.Id).AddArgument($pkg.Name).AddArgument([string]$pkg.AvailableVersion).AddArgument([bool]$pkg.PublisherCatalogMatch).AddArgument([string]$pkg.InstallVersion)
                        $out     = New-Object System.Management.Automation.PSDataCollection[psobject]
                        $emptyIn = New-Object System.Management.Automation.PSDataCollection[psobject]
                        $jobs += [pscustomobject]@{
                            Pipe = $ps; Handle = $ps.BeginInvoke($emptyIn, $out); Output = $out
                            Name = $pkg.Name; Id = $pkg.Id; Pct = -1; Done = $false; Result = $null; Started = (Get-Date)
                        }
                        Write-Host ("  [{0:HH:mm:ss}] 开始 {1}（{2}/{3}）" -f (Get-Date), $pkg.Name, $nextWingetJobIndex, $total) -ForegroundColor Cyan
                    }

                    Start-Sleep -Seconds 3
                    foreach ($j in @($jobs | Where-Object { -not $_.Done })) {
                        if ($j.Handle.IsCompleted) {
                            $j.Done = $true
                            # 注意：BeginInvoke 指定了输出缓冲区时，EndInvoke 不返回结果对象——
                            # 结果要从缓冲区里取（脚本块最后输出的带 ExitCode 属性的对象）
                            try   { [void]$j.Pipe.EndInvoke($j.Handle) } catch { }
                            $cand = @($j.Output) | Where-Object { $_ -and $_.PSObject.Properties['ExitCode'] } | Select-Object -Last 1
                            if ($cand) { $j.Result = $cand }
                            else {
                                $j.Result = [pscustomobject]@{
                                    Name=$j.Name; Id=$j.Id; Ok=$false; ExitCode=-1
                                    TerminationUnconfirmed=$true; RemainingProcessIds=@()
                                    Note='未返回结果，安装进程树状态无法确认'
                                }
                            }
                            $j.Pipe.Dispose()
                        } elseif (((Get-Date) - $j.Started).TotalMinutes -gt 30) {
                            # Invoke-WingetWithTimeout 的 25 分钟上限正常会先触发。若运行环境本身卡住，
                            # 这里停止 PowerShell 容器，但无法凭此确认 winget/安装器进程树已退出。
                            $j.Done = $true
                            try { $j.Pipe.Stop() } catch { }
                            try { $j.Pipe.Dispose() } catch { }
                            $j.Result = [pscustomobject]@{
                                Name=$j.Name; Id=$j.Id; Ok=$false; ExitCode=-1
                                TerminationUnconfirmed=$true; RemainingProcessIds=@()
                                Note='安装超过 30 分钟，PowerShell 作业已停止，但安装进程树终止未确认'
                            }
                        } else {
                            $j.Pct = -1
                            $cnt = $j.Output.Count
                            for ($k = $cnt - 1; $k -ge 0 -and $k -ge $cnt - 8; $k--) {
                                if ([string]$j.Output[$k] -match '(\d{1,3})\s*%') { $j.Pct = [int]$Matches[1]; break }
                            }
                        }
                        if ($j.Done -and $j.Result -and [bool]$j.Result.TerminationUnconfirmed) {
                            $appInstallBlocked = $true
                            $appBlockedReason = '应用安装进程树终止未确认，已停止剩余应用安装'
                            $script:HadErrors = $true
                            Write-Host ("  [阻断] {0} 的进程树终止未确认；后续应用不再启动。剩余 PID: {1}" -f
                                $j.Name, ((@($j.Result.RemainingProcessIds) -join ','))) -ForegroundColor Red
                        }
                    }
                    if ($appInstallBlocked) { break }

                    $done  = @($jobs | Where-Object { $_.Done }).Count
                    $parts = @()
                    foreach ($j in @($jobs | Where-Object { -not $_.Done })) {
                        if ($j.Pct -ge 0) { $parts += ('{0} {1}%' -f $j.Name, $j.Pct) }
                        else              { $parts += ('{0}(安装中)' -f $j.Name) }
                    }
                    if ($parts.Count -gt 0) {
                        Write-Host ('  [{0:HH:mm:ss}] 已完成 {1}/{2}  进行中: {3}' -f (Get-Date), $done, $total, ($parts -join '  |  ')) -ForegroundColor Cyan
                    }
                }

                $appResults = @($appResults) + @($jobs | ForEach-Object { $_.Result } | Where-Object { $_ })
                $pool.Close(); $pool.Dispose()
                if ($appInstallBlocked) {
                    $notStartedWinget = @($wingetQueue | Select-Object -Skip $nextWingetJobIndex)
                    foreach ($pkg in $notStartedWinget) {
                        $appResults += [pscustomobject]@{
                            Name=$pkg.Name; Id=$pkg.Id; Ok=$false; ExitCode=-1
                            Blocked=$true; TerminationUnconfirmed=$false; RemainingProcessIds=@()
                            Note=('未开始安装：' + $appBlockedReason)
                        }
                    }
                    $appBlockedCount += $notStartedWinget.Count
                }

                # ---- 直连安装包：winget 认不出安装来源的软件（WPS / 迅雷 / ToDesk 等）----
                # 这些包在 ARP 里的 ID 不是 winget 包，upgrade 清单里根本没有它们；
                # 但它们都有官方安装包直链，下载后静默安装 + 回验版本，效果与自动升级一致。
                # 串行执行：安装器之间会互相排队（MSI 尤其），并发只会互相抢锁报 1618。
                $directItems = @($installCandidates | Where-Object { $_.Excluded -ne '是' -and $_.Action -in @('自动安装','商店更新') })
                if ($directItems.Count -gt 0) {
                    Write-Host ''
                    Write-Host ("发现 {0} 个可用官方安装包直接升级的软件（winget 无法接管，改由内置下载器安装）：" -f $directItems.Count) -ForegroundColor Cyan
                    for ($directIndex = 0; $directIndex -lt $directItems.Count; $directIndex++) {
                        $d = $directItems[$directIndex]
                        if ($appInstallBlocked) {
                            $appResults += [pscustomobject]@{
                                Name=$d.Name; Id=$d.Id; Ok=$false; ExitCode=-1
                                Blocked=$true; TerminationUnconfirmed=$false; RemainingProcessIds=@()
                                Note=('未开始安装：' + $appBlockedReason)
                            }
                            $appBlockedCount++
                            continue
                        }
                        Write-Host ("  -> {0}  {1} -> {2}" -f $d.Name, $d.CurrentVersion, $d.AvailableVersion)
                        $lastPct = -1
                        $cb = {
                            param($bytes, $total)
                            if ($total -gt 0) {
                                $pct = [int]($bytes * 100 / $total)
                                if ($pct -ge $lastPct + 10) { $script:lastPct = $pct; Write-Host ("     下载 {0}% ({1:N0} MB)" -f $pct, ($bytes / 1MB)) -ForegroundColor DarkGray }
                            }
                        }.GetNewClosure()
                        # 交互式会话下允许走 UAC 提权（这些安装包都声明了 requireAdministrator）；
                        # 计划任务无桌面时提权必然失败，此时只报告「需要管理员」，不做无谓等待。
                        $installRan = $true
                        $dr = Invoke-USDirectUpdate -Item $d -OnProgress $cb -AllowElevation:([Environment]::UserInteractive) -RequireExactVersion -UserAuthorized:($d.Action -eq '商店更新')
                        $mark = if ($dr.Ok) { '[成功]' } else { '[失败]' }
                        $color = if ($dr.Ok) { 'Green' } else { 'Yellow' }
                        Write-Host ("     {0} {1}" -f $mark, $dr.Msg) -ForegroundColor $color
                        $directExitCode = if ([string]$dr.ExitCode -match '^-?\d+$') { [int]$dr.ExitCode } else { -1 }
                        $appResults += [pscustomobject]@{
                            Name=$dr.Name; Id=$dr.Id; Ok=[bool]$dr.Ok; ExitCode=$directExitCode
                            Blocked=$false; Stage=[string]$dr.Stage
                            ProcessTreeStopped=$dr.ProcessTreeStopped
                            TerminationUnconfirmed=[bool]$dr.TerminationUnconfirmed
                            RemainingProcessIds=@($dr.RemainingProcessIds)
                            Note=('[直连安装包/{0}] {1}' -f $dr.Origin, $dr.Msg)
                        }
                        if ($dr.TerminationUnconfirmed) {
                            $appInstallBlocked = $true
                            $appBlockedReason = '直连安装进程树终止未确认，已停止剩余应用安装'
                            $script:HadErrors = $true
                            $remainingDirect = @($directItems | Select-Object -Skip ($directIndex + 1))
                            foreach ($pendingDirect in $remainingDirect) {
                                $appResults += [pscustomobject]@{
                                    Name=$pendingDirect.Name; Id=$pendingDirect.Id; Ok=$false; ExitCode=-1
                                    Blocked=$true; TerminationUnconfirmed=$false; RemainingProcessIds=@()
                                    Note=('未开始安装：' + $appBlockedReason)
                                }
                            }
                            $appBlockedCount += $remainingDirect.Count
                            Write-Host ("  [阻断] {0}；剩余 {1} 个应用不再启动。" -f
                                $appBlockedReason, $remainingDirect.Count) -ForegroundColor Red
                            break
                        }
                    }
                }

                # 常见 winget 失败码翻译成人话（共享模块维护映射表；保留原始信息在 Note 中）
                foreach ($r in @($appResults)) {
                    if ($appInstallBlocked) {
                        if (-not (Test-AppInstallSucceeded -Result $r) -and
                            ([string]$r.Note -match '403|Forbidden|404|Not Found')) {
                            $r.Note += '；官方备用通道未尝试：应用安装已被阻断'
                        }
                    } elseif(-not (Test-AppInstallSucceeded -Result $r) -and ([string]$r.Note -match '403|Forbidden|404|Not Found')){
                        $fallbackItem=@($appUpdates|Where-Object {$_.Id -eq $r.Id}|Select-Object -First 1)
                        if($fallbackItem.Count -gt 0){
                            Write-Host ('  下载地址失效，正在刷新官方链接：'+$r.Name)
                            $originalExitCode = [string]$r.ExitCode
                            $retry=Invoke-USDirectUpdate -Item $fallbackItem[0] -RefreshInstaller -RequireExactVersion `
                                -ExcludeUrls @($r.FailedUrls) -DownloadTimeoutSec 600 -InstallTimeoutSec 600 `
                                -AllowElevation:([Environment]::UserInteractive)
                            $fallbackExitCode = if ([string]$retry.ExitCode -match '^-?\d+$') { [int]$retry.ExitCode } else { -1 }
                            $r | Add-Member -NotePropertyName OriginalExitCode -NotePropertyValue $originalExitCode -Force
                            $r | Add-Member -NotePropertyName FallbackExitCode -NotePropertyValue $fallbackExitCode -Force
                            $r | Add-Member -NotePropertyName FallbackOk -NotePropertyValue ([bool]$retry.Ok) -Force
                            if($retry.Ok){
                                $r.Ok=$true
                                # 成功由版本回验决定；退出码仍保留安装器原始值，绝不写成 0。
                                $r.ExitCode=$fallbackExitCode
                                $r.Note=('官方备用通道成功（原始退出码 {0}；回退退出码 {1}）：{2}' -f
                                    $originalExitCode, $fallbackExitCode, $retry.Msg)
                            }else{
                                $r.Ok=$false
                                $r.Note+='；备用通道：'+$retry.Msg
                            }
                            if ($retry.TerminationUnconfirmed) {
                                $r | Add-Member -NotePropertyName TerminationUnconfirmed -NotePropertyValue $true -Force
                                $r | Add-Member -NotePropertyName RemainingProcessIds -NotePropertyValue @($retry.RemainingProcessIds) -Force
                                $appInstallBlocked = $true
                                $appBlockedReason = '官方备用安装进程树终止未确认，已停止剩余应用安装'
                                $script:HadErrors = $true
                                Write-Host ("  [阻断] {0}；后续应用不再启动。" -f $appBlockedReason) -ForegroundColor Red
                            }
                        }
                    }
                    if (-not (Test-AppInstallSucceeded -Result $r) -and [string]$r.ExitCode -ne '0') {
                        $t = Get-WingetExitCodeNote -Code ([string]$r.ExitCode)
                        if ($t) { $r.Note = ('[' + $t + '] ' + $r.Note) }
                        # "新版本不适配本机"是版本对版本的性质，30 天内不再浪费尝试
                        if ([string]$r.ExitCode -eq '-1978335189' -and $r.Id) {
                            $skipMap[$r.Id] = @{ Exp = (Get-Date).AddDays(30).ToString('yyyy-MM-dd'); Reason = '新版本不适配本机系统' }
                            Write-Host ("  已加入自动跳过列表（30 天）: {0}" -f $r.Name) -ForegroundColor DarkYellow
                        }
                    }
                }
                # 持久化跳过列表（过滤掉已过期的）
                $skipMap.GetEnumerator() | Sort-Object Key |
                    ForEach-Object { '{0}|{1}|{2}' -f $_.Key, $_.Value.Exp, $_.Value.Reason } |
                    Set-Content -Path $skipFile -Encoding UTF8

                $appBlockedCount = @($appResults | Where-Object { $_.PSObject.Properties['Blocked'] -and [bool]$_.Blocked }).Count
                $appInstallOk = @($appResults | Where-Object { Test-AppInstallSucceeded -Result $_ }).Count
                $appInstallFail = @(
                    $appResults |
                        Where-Object {
                            -not (Test-AppInstallSucceeded -Result $_) -and
                            -not ($_.PSObject.Properties['Blocked'] -and [bool]$_.Blocked)
                        }
                ).Count
                Write-Host ("应用升级完成：成功 {0} 个，失败 {1} 个（明细如下，也可查看 AppInstallResults.csv）" -f $appInstallOk, $appInstallFail)
                $appResults | ForEach-Object {
                    $succeeded = Test-AppInstallSucceeded -Result $_
                    $isBlocked = $_.PSObject.Properties['Blocked'] -and [bool]$_.Blocked
                    $mark = if ($isBlocked -or [bool]$_.TerminationUnconfirmed) {
                        '[阻断]'
                    } elseif ($succeeded -and [string]$_.ExitCode -eq '0') {
                        '[成功]'
                    } elseif ($succeeded) {
                        ('[成功:原始退出码 ' + $_.ExitCode + ']')
                    } else {
                        ('[失败:' + $_.ExitCode + ']')
                    }
                    Write-Host ("  {0} {1}" -f $mark, $_.Name)
                }
                Export-SafeCsv $appResults $appInstCsv

                $remaining = @()
                if ($appInstallBlocked) {
                    Write-Host '复查已跳过：安装器进程树终止未确认，禁止再次启动 winget。' -ForegroundColor Red
                } else {
                    try {
                        $remaining = @(Get-WingetUpgradeList | Where-Object { -not (Test-Excluded $_) })
                        $autoSkipped = @($remaining | Where-Object { $skipMap.ContainsKey($_.Id) }).Count
                    } catch {
                        $script:HadErrors = $true
                        Write-Host ('[错误] 安装后 winget 复查失败：' + $_.Exception.Message) -ForegroundColor Red
                    }
                }
                $wingetPending = @($remaining | Where-Object { -not $skipMap.ContainsKey($_.Id) }).Count
                $unresolvedAppPending = $manualCount + $steamCount + $resourceCount + $appInstallFail + $appBlockedCount
                $appPending = [Math]::Max($wingetPending, $unresolvedAppPending)
                Write-Host ("复查：winget 仍有 {0} 个可升级项，另有 {1} 个跳过项；综合未完成 {2} 项。" -f $wingetPending, $autoSkipped, $appPending)
                }
            }
        } catch {
            $script:HadErrors = $true
            Write-Host ("[错误] winget 检查失败: {0}" -f $_.Exception.Message) -ForegroundColor Red
        }
    }

    # ---------------- 3. Windows 更新 / 驱动更新（后台作业已在主流程开始时启动） ----------------
    if ($SkipWindowsUpdate) {
        Write-Section '[3/6] Windows 更新检查（已跳过）'
    } else {
        Write-Section '[3/6] Windows 更新 / 驱动更新检查（与前面部分并行执行，等待结果）'
        $wuResults = @()
        $wuTimedOut = [bool]$wuPreWaitTimedOut
        if ($wuPipe) {
            # 搜索阶段 12 分钟看门狗：坏网络 / 代理下 COM Search 可能长时间无响应；
            # 进入安装阶段后不再设整体超时（系统更新下载可达数 GB，由计划任务 3 小时上限兜底）
            $deadline = $wuStart.AddMinutes(12)
            while ($wuState.State -ne 'done') {
                Show-QueuedProgress -Queue $wuQueue
                if ($wuState.State -ne 'installing' -and (Get-Date) -gt $deadline) {
                    try { $wuPipe.Stop() } catch { }
                    $wuState.HadErrors = $true
                    $wuState.Error = '搜索超时（12 分钟无响应）'
                    $wuState.State = 'done'
                    $wuTimedOut = $true
                    Write-Host '[超时] Windows 更新搜索超过 12 分钟未完成，本次跳过（网络不佳时常见，可稍后重试）' -ForegroundColor Yellow
                } else {
                    Start-Sleep -Seconds 2
                }
            }
            Show-QueuedProgress -Queue $wuQueue
            if (-not $wuTimedOut) {
                try { [void]$wuPipe.EndInvoke($wuHandle) } catch { }
                try { $wuPipe.Dispose() } catch { }
            } else {
                # 挂起的 COM 搜索可能无法立即中断：不再等待，后台线程随进程退出收尾
                Write-Host '（超时的后台搜索线程随本次运行退出自动结束，不影响报告生成）' -ForegroundColor DarkGray
            }
            if ($wuState.HadErrors) { $script:HadErrors = $true }
            $wuResults = @($wuState.Rows | Where-Object { $_ })
            $needReboot = [bool]$wuState.NeedReboot
            if ($wuState.InstallRan) { $installRan = $true }
        }

        $wuCount       = @($wuResults).Count
        $wuDriverCount = @($wuResults | Where-Object { $_.Type -eq '驱动程序' }).Count
        $wuSecCount    = @($wuResults | Where-Object { $_.Severity }).Count
        Write-Host ("共发现 {0} 个待安装更新（驱动 {1} 个 / 安全相关 {2} 个）" -f $wuCount, $wuDriverCount, $wuSecCount)
        if ($wuCount -gt 0) {
            $wuResults | Select-Object Type,
                                          @{n='Title';e={ if ($_.Title -and $_.Title.Length -gt 60) { $_.Title.Substring(0, 60) + '…' } else { $_.Title } }},
                                          KB, SizeMB |
                Format-Table -AutoSize | Out-String -Width 200 | Write-Host
        }
        Export-SafeCsv $wuResults $wuUpdCsv
    }

    # ---------------- 4. 第三方驱动清单 ----------------
    if ($SkipDriverInventory) {
        Write-Section '[4/6] 驱动清单（已跳过）'
    } else {
        Write-Section '[4/6] 全部驱动清单'
        try {
            # 统一走共享模块的驱动清单：去重口径与 GUI 一致，另带类别 / 虚拟设备 / 陈旧度 / 无效日期标注
            $drvAll = @(Get-USDriverInventory)
            $drvStore = @()
            try {
                $drvStore = @(Get-USDriverStoreInventory)
            } catch {
                $script:HadErrors = $true
                Write-Host ("[错误] 驱动存储包枚举失败: {0}" -f $_.Exception.Message) -ForegroundColor Red
            }
            $drvHealth = Get-USDriverHealth -Rows $drvAll -StoreRows $drvStore
            $drivers = @($drvAll | Select-Object Device, Version, Date, Provider, Inf, Kind, Class, AgeDays, AgeLabel, Virtual, Instances)
            $driverStore = @($drvStore | Select-Object Device, PublishedName, OriginalName, Provider, Class, Version, Date, Signer)
            $driverCount = @($drivers).Count
            Write-Host ("共 {0} 个活动驱动条目（{1} 个设备实例）：真实硬件 {2} / 软件组件 {3} / 虚拟设备 {4}" -f
                $driverCount, $drvHealth.Instances, $drvHealth.RealHardware, $drvHealth.Component, $drvHealth.Virtual)
            Write-Host ("  驱动存储包：{0} 个（与活动实例口径不同，不能相加为唯一硬件数）" -f $drvHealth.StorePackages)
            Write-Host ("  陈旧度：3 年以上 {0} 个 / 5 年以上 {1} 个 / 无效日期 {2} 个（不参与判断）" -f
                $drvHealth.Over3Years, $drvHealth.Over5Years, $drvHealth.InvalidDate)
            Export-SafeCsv $drivers $driverCsv
            Export-SafeCsv $driverStore $driverStoreCsv
        } catch {
            $script:HadErrors = $true
            Write-Host ("[错误] 驱动枚举失败: {0}" -f $_.Exception.Message) -ForegroundColor Red
        }
    }

    # ---------------- 5. Windows 组件检查 ----------------
    if ($SkipComponents) {
        Write-Section '[5/6] Windows 组件检查（已跳过）'
    } else {
        Write-Section '[5/6] Windows 组件检查（只检查本机已安装的组件）'
        try {
            $runtimeArgs = @{}
            if ($resources) { $runtimeArgs.RuntimeRows = @($resources.Rows | Where-Object PackageId) }
            $components = Get-ComponentRows -CatalogPath (Join-Path $ReportRoot '.catalog') -MaxParallel $MaxParallel -PublisherVersions $publisherVersions @runtimeArgs
        } catch {
            $components = @()
            $script:HadErrors = $true
            Write-Host ("[错误] 组件检查失败: {0}" -f $_.Exception.Message) -ForegroundColor Red
        }

        $componentCount = @($components).Count
        $compPending    = @($components | Where-Object { $_.Status -eq '有新版本' }).Count
        Write-Host ("共检查 {0} 个本机已安装的组件，其中 {1} 个有新版本" -f $componentCount, $compPending)
        if ($compPending -gt 0) {
            $components | Where-Object { $_.Status -eq '有新版本' } |
                Select-Object Component, LocalVersion, LatestVersion |
                Format-Table -AutoSize | Out-String -Width 200 | Write-Host
        }
        Export-SafeCsv $components $compCsv

        # 命令行显式安装时，运行库与界面共用同架构安装、签名校验和回验。
        if ($Install -and $appInstallBlocked) {
            Write-Host ('  [阻断] {0}；Windows 组件升级未开始。' -f $appBlockedReason) -ForegroundColor Red
        } elseif ($Install) {
            $upgradable = @($components | Where-Object { $_.Status -eq '有新版本' -and ($_.ResourceId -or ($_.InstallVersion -and $_.Note -match 'winget:\s*(\S+)')) })
            foreach ($c in $upgradable) {
                if ($c.ResourceId) {
                    if ((Test-UpdateScanExcluded -Name $c.Component -Id $c.ResourceId -Tokens $excludeList) -or
                        (Test-UpdateScanExcluded -Name '' -Id $c.ResourcePackageId -Tokens $excludeList) -or $skipMap.ContainsKey($c.ResourceId) -or
                        $skipMap.ContainsKey($c.ResourcePackageId)) { continue }
                    $item = [pscustomobject]@{Id=$c.ResourceId; Action='资源更新'; AvailableVersion=$c.LatestVersion}
                    Write-Host ("  [组件升级] {0} ({1} -> {2}) ..." -f $c.Component,$c.LocalVersion,$c.LatestVersion)
                    $result = Invoke-USAppResourceUpdate -Item $item -UserAuthorized
                    Write-Host ('      ' + $result.Msg)
                    if ($result.Ok) {
                        $installRan = $true
                        $compPending--
                        if (-not $SkipWinget -and $appPending -gt 0) { $appPending-- }
                    } elseif (-not $result.Pending) { $script:HadErrors = $true }
                    if ($result.TerminationUnconfirmed) {
                        $appInstallBlocked = $true
                        $appBlockedReason = $result.Msg
                        break
                    }
                    continue
                }
                $cid = $c.Note -replace '^.*winget:\s*', ''
                # 组件同样遵守排除清单（GUI 的 SkipApps / 菜单的 Excludes 都生效）
                if (Test-Excluded ([pscustomobject]@{ Name = $c.Component; Id = $cid })) {
                    Write-Host ("  [组件升级] {0} 在排除清单中，跳过" -f $c.Component) -ForegroundColor DarkYellow
                    continue
                }
                Write-Host ("  [组件升级] {0}  ({1} -> {2}) ..." -f $c.Component, $c.LocalVersion, $c.LatestVersion)
                $componentArgs = @('upgrade', '--id', $cid, '--exact', '--source', 'winget', '--version', $c.InstallVersion, '--silent',
                                   '--accept-package-agreements', '--accept-source-agreements',
                                   '--disable-interactivity')
                $componentRun = Invoke-WingetWithTimeout -Arguments $componentArgs -TimeoutSec 1500
                $componentActual = $null
                $componentVerified = $false
                if (-not [bool]$componentRun.TerminationUnconfirmed) {
                    try { $componentActual = Get-USInstalledWingetVersion -Id $cid } catch { }
                    if ($componentActual -and $c.LatestVersion) {
                        $componentCmp = Compare-Version -A ([string]$componentActual) -B ([string]$c.LatestVersion)
                        $componentVerified = ($null -ne $componentCmp -and $componentCmp -ge 0)
                    }
                }
                if ($componentVerified -and -not [bool]$componentRun.TerminationUnconfirmed) {
                    Write-Host ('      升级成功（版本回验：{0}）' -f $componentActual) -ForegroundColor Green
                    $installRan = $true
                } else {
                    $componentStatus = if ($componentRun.TimedOut) {
                        '安装超时'
                    } elseif ([bool]$componentRun.TerminationUnconfirmed) {
                        '进程树终止未确认'
                    } else {
                        '版本回验未达到 ' + $c.LatestVersion + '（当前 ' + $(if ($componentActual) { $componentActual } else { '读不到版本' }) + '）'
                    }
                    Write-Host ('      升级失败：{0}（winget 退出码 {1}），组件可能由自带更新器稍后完成' -f
                        $componentStatus, $componentRun.ExitCode) -ForegroundColor Yellow
                    $script:HadErrors = $true
                }
                if ([bool]$componentRun.TerminationUnconfirmed) {
                    $appInstallBlocked = $true
                    $appBlockedReason = '组件安装进程树终止未确认，已停止剩余组件安装'
                    Write-Host ("  [阻断] {0}；后续组件不再启动。" -f $appBlockedReason) -ForegroundColor Red
                    break
                }
            }
        }
    }

    # ---------------- 附加任务：垃圾清理（-CleanJunk，可随每日计划任务自动执行） ----------------
    $junkFreed = 0
    if ($CleanJunk) {
        Write-Section '[附加] 自动垃圾清理（临时文件 / 更新缓存 / 缩略图 / 错误报告）'
        try {
            # 只清理常规安全类别；回收站与传递优化不碰（回收站是用户数据，传递优化需单独接口）。
            # 新文件保护窗：修改时间晚于 JunkMinAgeHours 的文件一律跳过（正在使用的安装包 / 下载）
            $jc = Invoke-JunkCleanup -CategoryIds @('usertemp', 'wintemp', 'wucache', 'thumbs', 'werdump') `
                                     -MinAgeHours $junkAgeHours -AuditLogPath (Join-Path $ReportRoot 'Cleanup.log')
            $junkFreed = [long]$jc.FreedBytes
            if ($jc.RecentSkipped -gt 0) {
                Write-Host ('已按保护窗跳过最近 {0} 小时内的新文件 {1} 个。' -f $junkAgeHours, $jc.RecentSkipped) -ForegroundColor DarkGray
            }
            if ($junkFreed -gt 0) {
                Write-Host ("垃圾清理完成，共释放 {0:N1} MB。" -f ($junkFreed / 1MB)) -ForegroundColor Green
            } else {
                Write-Host '没有发现可清理的垃圾文件，或文件均被占用。'
            }
        } catch {
            # 清理失败不影响扫描结果与退出码语义
            Write-Host ('[提示] 垃圾清理未完成: {0}' -f $_.Exception.Message) -ForegroundColor DarkYellow
        }
    }

    # ---------------- 6. 摘要 ----------------
    Write-Section '[6/6] 扫描摘要'
    $lines  = @()
    $lines += ('====== 每日更新扫描摘要  {0}  (UpdateScan v{1}) ======' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), (Get-UpdateScanVersion))
    $lines += ('已安装软件        : {0} 个（应用 {1} / 便携 {2} / 组件 {3}）' -f $softwareCount, $kindApp, $kindPort, $kindComp)
    $lines += ('应用更新候选      : {0} 个（WinGet {1} / 原厂安装 {2} / 商店 {3} / Steam {4} / 资源 {5} / 等待或需交互 {6}）' -f $appCount, $autoCount, $directCount, $storeCount, $steamCount, $resourceCount, $manualCount)
    if (-not $SkipWinget) {
        $lines += ('官网实时查询      : 请求 {0} 项，失败 {1} 项' -f $publisherQueryCount, $publisherQueryFailures)
    }
    if ($installRan -or $appInstallBlocked) {
        $lines += ('应用安装结果      : 成功 {0} 个，失败 {1} 个，阻断 {2} 个' -f $appInstallOk, $appInstallFail, $appBlockedCount)
    }
    if ($excludedCount -gt 0) { $lines += ('已排除不更新      : {0} 个（关键词: {1}）' -f $excludedCount, ($excludeList -join '、')) }
    if ($autoSkipped -gt 0)   { $lines += ('自动跳过(不适配)  : {0} 个（30 天内不重试，见 .skipapps）' -f $autoSkipped) }
    $lines += ('Windows 待装更新  : {0} 个（驱动 {1} 个 / 安全相关 {2} 个）' -f $wuCount, $wuDriverCount, $wuSecCount)
    $lines += ('Windows 组件      : 检查 {0} 项，{1} 项有新版本' -f $componentCount, $compPending)
    $lines += ('第三方驱动        : {0} 个（清单见 Drivers.csv）' -f $driverCount)
    if ($CleanJunk)  { $lines += ('垃圾清理          : 释放 {0} MB（临时文件 / 更新缓存等，不含回收站）' -f [math]::Round($junkFreed / 1MB, 1)) }
    if ($needReboot) { $lines += '系统状态          : 需要重启以完成已安装的更新' }
    if ($appInstallBlocked) { $lines += ('应用安装状态      : 已阻断（{0}；未开始 {1} 个）' -f $appBlockedReason, $appBlockedCount) }
    $lines += ('报告目录          : {0}' -f $runDir)
    $lines += ('整体结论          : {0}' -f $(if ($appInstallBlocked) {
        '应用安装已阻断，本次运行失败'
    } elseif ($script:HadErrors) {
        '本次运行有错误，请查看明细'
    } elseif (($appPending + $wuCount + $compPending) -gt 0) {
        '发现可用更新，请查看上方明细'
    } else {
        '一切正常，没有发现可用更新'
    }))

    $lines | Set-Content -Path $summaryTxt -Encoding UTF8
    # 固定路径的最新摘要，不用翻时间戳目录
    Copy-Item $summaryTxt (Join-Path $ReportRoot '最新摘要.txt') -Force
    # 标准化机器可读 JSON 报告契约（供多机巡检、IT 监控、自动化脚本与 MCP / AI 客户端直接消费）
    try {
        $jsonReportPath = Join-Path $runDir 'ScanReport.json'
        $engSuites = @()
        try { $engSuites = @(Find-USSensitiveEngineeringSoftware -Installed $swRaw -ExcludeTokens $excludeList) } catch { }
        $reportObj = [ordered]@{
            SchemaVersion     = 1
            UpdateScanVersion = (Get-UpdateScanVersion)
            Platform          = 'win32'
            OSRelease         = ('Windows ' + [System.Environment]::OSVersion.Version.ToString())
            Timestamp         = (Get-Date -Format 'o')
            ElapsedSeconds    = [math]::Round(((Get-Date) - $runStart).TotalSeconds, 2)
            ComputerName      = [string]$env:COMPUTERNAME
            IsAdmin           = [bool]$isAdmin
            HadErrors         = [bool]$script:HadErrors
            NeedsReboot       = [bool]$needReboot
            InstallExecuted   = [bool]$installRan
            InstallBlocked    = [bool]$appInstallBlocked
            ExcludedKeywords  = @($excludeList)
            Hardware          = $systemProfile
            Counts            = [ordered]@{
                InstalledTotal      = $softwareCount
                InstalledApps       = $kindApp
                InstalledPortable   = $kindPort
                InstalledComponents = $kindComp
                AppCandidates       = $appCount
                AutoUpgradable      = $autoCount
                DirectInstall       = $directCount
                StoreCandidates     = $storeCount
                SteamCandidates     = $steamCount
                ResourceCandidates  = $resourceCount
                ManualOrConfirm     = $manualCount
                Excluded            = $excludedCount
                AutoSkipped         = $autoSkipped
                PublisherRequested  = $publisherQueryCount
                PublisherFailed     = $publisherQueryFailures
                WindowsUpdates      = $wuCount
                WindowsDriverUpdates= $wuDriverCount
                WindowsSecurityUpdates = $wuSecCount
                ComponentsChecked   = $componentCount
                ComponentUpdates    = $compPending
                ActiveDrivers       = $driverCount
                EngineeringSuitesDetected    = $engSuites.Count
                EngineeringSuitesUnprotected = @($engSuites | Where-Object { -not $_.AlreadyProtected }).Count
                InstallSucceeded    = $appInstallOk
                InstallFailed       = $appInstallFail
                InstallBlocked      = $appBlockedCount
            }
            ReportDirectory   = $runDir
            EngineeringSuites = $engSuites
            AppUpdates        = @($appUpdates)
            InstallResults    = @($appResults)
        }
        $jsonText = $reportObj | ConvertTo-Json -Depth 6
        [System.IO.File]::WriteAllText($jsonReportPath, $jsonText, (New-Object System.Text.UTF8Encoding($false)))
        Copy-Item -LiteralPath $jsonReportPath -Destination (Join-Path $ReportRoot 'LatestReport.json') -Force
        $htmlReportPath = Join-Path $runDir 'Report.html'
        $null = Export-USHtmlReport -OutputPath $htmlReportPath -ReportDir $runDir -ReportRoot $ReportRoot `
            -ExcludeTokens $excludeList -AppUpdates $appUpdates -HardwareProfile $systemProfile -InstalledTotal $softwareCount -DriverTotal $driverCount
        Copy-Item -LiteralPath $htmlReportPath -Destination (Join-Path $ReportRoot 'LatestReport.html') -Force
    } catch { }
    # 桌面通知（通知中心；点击打开报告文件夹；失败静默忽略）
    $pending = $appPending + $wuCount + $compPending
    $tTitle  = if ($script:HadErrors) { 'UpdateScan：本次运行有错误（详见报告 Scan.log）' }
               elseif ($needReboot)   { 'UpdateScan：更新完成，建议重启' }
               else { 'UpdateScan 每日更新报告' }
    $tBody   = if ($appInstallBlocked) { ('应用安装已阻断：{0}；剩余待处理 {1} 项' -f $appBlockedReason, $pending) }
               elseif ($installRan) { ('自动更新流程结束，剩余待处理 {0} 项' -f $pending) }
               elseif ($pending -gt 0) { ('发现 {0} 项可用更新：应用 {1} · Windows/驱动 {2} · 组件 {3}' -f $pending, $appPending, $wuCount, $compPending) }
               else { '一切正常，没有发现可用更新' }
    if ($CleanJunk -and $junkFreed -gt 0) { $tBody += ('；已清理垃圾 {0:N1} MB' -f ($junkFreed / 1MB)) }
    Show-UpdateToast -Title $tTitle -Body $tBody -LaunchPath $ReportRoot
    # 追加历史趋势记录（菜单 11 可查看）
    try {
        $histFile = Join-Path $ReportRoot 'history.csv'
        [pscustomobject]@{
            时间     = (Get-Date -Format 'yyyy-MM-dd HH:mm')
            已装软件 = $softwareCount
            待升应用 = $appPending
            排除     = $excludedCount
            自动跳过 = $autoSkipped
            Win更新  = $wuCount
            其中驱动 = $wuDriverCount
            组件待更 = $compPending
            清理MB   = [math]::Round($junkFreed / 1MB, 1)
            需重启   = $(if ($needReboot) { '是' } else { '否' })
            执行安装 = $(if ($installRan) { '是' } else { '否' })
            应用成功 = $appInstallOk
            应用失败 = $appInstallFail
            应用阻断 = $appBlockedCount
            耗时秒   = [int]((Get-Date) - $runStart).TotalSeconds
            有错误   = $(if ($script:HadErrors) { '是' } else { '否' })
        } | Export-Csv -Path $histFile -Append -NoTypeInformation -Encoding UTF8
    } catch { }
    Write-Host ''
    $lines | ForEach-Object { Write-Host $_ }
    Write-Host ''
}
catch {
    # 主流程兜底：任何未捕获异常不再"静默丢失"——如实记录、尽量留一份错误摘要、退出码正确返回 2
    $script:HadErrors = $true
    Write-Host ("[错误] 运行中断: {0}" -f $_.Exception.Message) -ForegroundColor Red
    try {
        $errLines = @(
            ('====== UpdateScan 运行异常  {0}  (UpdateScan v{1}) ======' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), (Get-UpdateScanVersion)),
            ('错误: {0}' -f $_.Exception.Message),
            '',
            '本次运行的完整摘要未能生成（流程在中途中断）。完整过程见同目录 Scan.log。'
        )
        $errLines | Set-Content -Path $summaryTxt -Encoding UTF8
        Copy-Item $summaryTxt (Join-Path $ReportRoot '最新摘要.txt') -Force
    } catch { }
}
finally {
    # 「今天已跑」放在 finally 写：第 1 行日期，第 2 行结果（ok/failed）。
    # 出错的日子标记为 failed，-OnceDaily 的开机补跑会重试；成功才视为"今天已完成"。
    $runStatus = if ($script:HadErrors) { 'failed' } else { 'ok' }
    try {
        Set-Content -Path $stateFile -Value @((Get-Date -Format 'yyyy-MM-dd'), $runStatus) -Encoding UTF8
    } catch { }
    try { Stop-Transcript | Out-Null } catch { }
}

# 退出码：0 无更新；1 有更新（含安装后仍有剩余）；2 有错误
$totalPending = $appPending + $wuCount + $compPending
if ($script:HadErrors -or $appInstallBlocked) { exit 2 }
elseif ($totalPending -gt 0) { exit 1 }
else                         { exit 0 }
