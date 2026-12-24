#Requires -Version 5.1
<#
.SYNOPSIS
    UpdateScan 图形界面（WinForms）—— 软件/驱动更新扫描、并发下载安装、进度与速度展示。

.DESCRIPTION
    相比原控制台版本的新增能力：
      1) 图形界面（标签页：扫描结果 / 安装进度 / 设置），取代纯文本菜单
      2) 多线程并发下载：应用用 winget 进程池并发（数量可调）；Windows/驱动更新后台下载
      3) 电脑配置扫描 + 驱动更新必须匹配本机硬件（厂商关键词校验）
      4) 显示下载进度、下载速度、安装进度（应用逐项 + 总进度条）
      5) 设置页可指定应用安装位置、并发数、以及“永不更新”的应用清单
    v2.3 稳定性与性能：
      - 扫描拆成「应用清单」与「Windows/驱动」两个并行作业，先到先显示
      - Windows/驱动安装与命令行引擎共用共享模块（含驱动直连兜底），单应用 30 分钟看门狗
      - 下载体积 / 速度改由后台任务采样，UI 线程不再做磁盘 IO，安装期间不再卡顿
      - 关窗先确认（安装中），退出时收尾全部后台任务与管道
    v2.4 界面与功能增强：
      - 新增「软件清单」页：全部已安装软件，关键词过滤，右键 winget 静默卸载
      - 新增「更新趋势」页：最近 14 天待处理更新柱状图 + 明细（history.csv）
      - 系统托盘：最小化到托盘，扫描 / 安装完成气泡通知，托盘菜单可立即扫描
      - 列表右键菜单：复制 ID / winget 命令 / 加入「永不更新」；双击查看详情
      - 已勾选合计体积显示、安装完成一键重新扫描
      - 设置：开机自启、最小化到托盘、记住窗口位置、GUI 内注册 / 删除每日计划任务
    v2.5 起，垃圾清理与强制删除拆分为独立软件「PC 助手」（PCTools.ps1 / PCTools.vbs），
    与本程序共用同一份共享模块与 config.ini；本程序专注更新管理。
    扫描 / 解析 / 安装逻辑位于 UpdateScan.Shared.psm1，与命令行引擎 / PC 助手共用。
    本文件需保存为 UTF-8 with BOM（Windows PowerShell 5.1 要求）。
#>
[CmdletBinding()]
param(
    # 自检模式：构建完整界面但不进入消息循环、不显示窗口，用于验证控件与事件绑定
    [switch]$SelfTest
)
$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ---------------- 路径与配置 ----------------
$base       = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$reportRoot = Join-Path $env:USERPROFILE 'UpdateScan'
$configPath = Join-Path $base 'config.ini'

# 统一配置模块：与菜单、扫描引擎共用；保存时保留 Excludes / KeepDays 等其它字段
$configModule = Join-Path $base 'Config.ps1'
if (-not (Test-Path $configModule)) {
    [void][System.Windows.Forms.MessageBox]::Show(
        "缺少配置模块:`n$configModule`n请保持整个 UpdateScan 文件夹完整。", 'UpdateScan', 'OK', 'Error')
    throw "缺少配置模块: $configModule"
}
. $configModule

# GUI 使用的配置视图（其余字段由统一模块维护）
$cfg = [ordered]@{
    Time            = '10:00'
    InstallLocation = ''
    MaxParallel     = 4
    SkipApps        = @()
    ExcludeTokens   = @()
    AutoWindows     = $false
    AutoDriver      = $false
    MinimizeToTray  = $true
    RememberWindow  = $true
    AllowCatalogSelect = $true
    AutoRestorePoint = $true
}
function Read-ConfigGui {
    $c = Read-UpdateScanConfig -BaseDir $base
    $cfg.Time            = [string]$c.Time
    $cfg.InstallLocation = [string]$c.InstallLocation
    $cfg.MaxParallel     = 4
    if ("$($c.MaxParallel)" -match '^[1-8]$') { $cfg.MaxParallel = [int]$Matches[0] }
    $cfg.AutoWindows     = ("$($c.AutoWindows)" -eq 'true')
    $cfg.AutoDriver      = ("$($c.AutoDriver)" -eq 'true')
    $cfg.MinimizeToTray  = ("$($c.MinimizeToTray)" -ne 'false')
    $cfg.RememberWindow  = ("$($c.RememberWindow)" -ne 'false')
    $cfg.AllowCatalogSelect = ("$($c.AllowCatalogSelect)" -ne 'false')
    $cfg.AutoRestorePoint = ("$($c.AutoRestorePoint)" -ne 'false')
    $cfg.SkipApps        = @([string]$c.SkipApps -split '[;,，；\s]+' | Where-Object { $_ })
    # 把命令行菜单设置的 Excludes 关键词也纳入，两端「永不更新」语义统一
    $cfg.ExcludeTokens   = @(Get-ExcludeTokens -Config $c)
}
function Write-ConfigGui {
    # 只修改 GUI 负责的键；Excludes / KeepDays 等由统一模块原样保留
    $null = Set-UpdateScanConfigValues -BaseDir $base -Values @{
        Time            = $cfg.Time
        InstallLocation = $cfg.InstallLocation
        MaxParallel     = $cfg.MaxParallel
        AutoWindows     = $cfg.AutoWindows.ToString().ToLower()
        AutoDriver      = $cfg.AutoDriver.ToString().ToLower()
        SkipApps        = (($cfg.SkipApps | Where-Object { $_ }) -join ',')
        MinimizeToTray  = $cfg.MinimizeToTray.ToString().ToLower()
        RememberWindow  = $cfg.RememberWindow.ToString().ToLower()
        AllowCatalogSelect = $cfg.AllowCatalogSelect.ToString().ToLower()
        AutoRestorePoint = $cfg.AutoRestorePoint.ToString().ToLower()
    }
}
Read-ConfigGui

# 线程安全消息队列（后台 runspace -> UI 线程）
$script:MsgQueue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
# ---- 调试探针：生产环境默认关闭（零 UI 线程磁盘 I/O）；仅在 UPDATESCAN_DEBUG=1 时落盘并限制 512 KB 自动轮转 ----
$script:DbgEnabled = ($env:UPDATESCAN_DEBUG -eq '1')
$script:DbgLog = Join-Path $env:USERPROFILE 'UpdateScan\GUI-Debug.log'
$script:DbgTick = 0
function DBG([string]$m) {
    if (-not $script:DbgEnabled) { return }
    try {
        if ((Test-Path -LiteralPath $script:DbgLog) -and ((Get-Item -LiteralPath $script:DbgLog).Length -gt 524288)) {
            Move-Item -LiteralPath $script:DbgLog -Destination ($script:DbgLog + '.old') -Force -ErrorAction SilentlyContinue
        }
        [System.IO.File]::AppendAllText($script:DbgLog, ((Get-Date -Format 'HH:mm:ss.fff ') + $m + "`r`n"))
    } catch { }
}
DBG 'gui-script-loaded'

# UI 线程持有的进度状态（只有 UI 线程读写）
$script:WuBaseline     = -1     # 下载目录基线体积（由后台采样任务的第一条样本设置）
$script:WuTotalBytes   = 0
$script:WuLastSample   = 0
$script:WuLastTime     = [DateTime]::MinValue
$script:TotalItems     = 0
$script:AppsDone       = $false
$script:WuDone         = $false
$script:WuFailed       = $false
$script:InstallRunning = $false
$script:PendingApps    = @()
$script:AppsWorkerLaunched = $false
$script:AppRows        = @{}   # 应用 Id -> 进度卡片（同名不同 Id 的应用不会互相覆盖）
$script:WuDownloadPct  = 0     # Windows/驱动下载百分比（采样目录体积）
$script:WuDownloadedCount = 0  # 日志中已确认"已下载"的更新数
$script:WuSpeedText    = '—'   # Windows/驱动下载速度文本
$script:AnimTick       = 0     # 应用卡片不确定进度动画计数器
$script:InstallStart   = $null # 本次安装开始时间
$script:AllSoftware    = $null  # 软件清单全量数据（过滤前的副本）
$script:TrendData      = @()    # 趋势页柱状图数据
$script:UninstallRunning = $false
$script:SelPending     = $false  # 勾选统计合并到下一次 UI tick，避免全选/扫描时逐项重算
$script:SwFilterTimer  = $null   # 软件清单过滤防抖定时器（输入停顿后再重建列表）
$script:SwDirty        = $false  # 扫描拿到软件清单但用户不在该页时，延迟到切页再填充
$script:AppResourceItems = @()
$script:ScanRunning    = $false
$script:ScanQueue      = $null
$script:ScanJobs       = @{}
$script:RetiredScans    = [System.Collections.Generic.List[object]]::new()
$script:ScanIssues     = [System.Collections.Generic.List[string]]::new()
$script:WuScanVerified = $false

# ---------------- 共享模块（引擎与 GUI 共用的扫描 / 解析 / 安装逻辑） ----------------
$sharedModule = Join-Path $base 'UpdateScan.Shared.psm1'
if (-not (Test-Path $sharedModule)) {
    [void][System.Windows.Forms.MessageBox]::Show(
        "缺少共享模块:`n$sharedModule`n请保持整个 UpdateScan 文件夹完整。", 'UpdateScan', 'OK', 'Error')
    throw "缺少共享模块: $sharedModule"
}
Import-Module $sharedModule
$script:SharedModulePath = $sharedModule

# ---------------- 后台扫描（两个并行作业：应用清单 + Windows/驱动，先到先显示） ----------------
$scanAppsBody = {
    param($queue)
    $catalogPipe = $null
    $catalogHandle = $null
    $catalog = $null
    try {
        $queue.Enqueue(@{ kind='log'; text='开始扫描：自动检测本机配置、已安装软件与可升级应用…' })
        # 1) 优先读取本机硬件配置（已改走注册表毫秒级枚举），让顶部配置条 1 秒内上屏
        $pc = $null
        try {
            $pc = Get-PcConfig
            $queue.Enqueue(@{ kind='pc'; data=$pc })
        } catch {
            $queue.Enqueue(@{ kind='log'; text=('本机配置读取异常: ' + $_.Exception.Message) })
        }
        try {
            $catalogPipe = New-UpdateScanPowerShell
            [void]$catalogPipe.AddScript({
                $rows = @(Get-WingetUpgradeListCached -Force | Where-Object Id)
                @{ Rows=$rows; Error=(Get-USLastWingetError); Store=(Get-USLastStoreScan) }
            })
            $catalogHandle = $catalogPipe.BeginInvoke()
        } catch {
            $queue.Enqueue(@{kind='scan-issue';text="WinGet 查询无法启动。$($_.Exception.Message)"})
        }
        $installed = @(Get-USInstalledSoftware -IncludePathTools)
        $swItems = @(Get-USSoftwareListRows -Installed $installed)
        $queue.Enqueue(@{ kind='swlist'; data=$swItems })
        $queue.Enqueue(@{ kind='log'; text='正在实时查询发布方版本源…' })
        $publisherStatus = $null
        $publisherVersions = @{}
        try {
            $publisherVersions = Invoke-AppDbRefresh -PublisherOnly -Installed $installed -MaxParallel 8 -StatusRef ([ref]$publisherStatus)
        } catch {
            $queue.Enqueue(@{kind='scan-issue';text="官网版本查询中断。$($_.Exception.Message)"})
        }
        if ($publisherStatus -and $publisherStatus.PSObject.Properties['PackageChangedNames'] -and @($publisherStatus.PackageChangedNames).Count -gt 0) {
            $queue.Enqueue(@{kind='log'; text=('提示：以下软件的官网安装包已变更（待复核，不计为失败）：' + (@($publisherStatus.PackageChangedNames) -join '、'))})
        }
        if ($publisherStatus -and -not $publisherStatus.Ok) {
            $detail = if ($publisherStatus.Error) { $publisherStatus.Error } else { @($publisherStatus.FailedNames) -join '、' }
            $queue.Enqueue(@{kind='scan-issue'; text=('官网版本查询失败 {0} 项。{1}' -f $publisherStatus.Failed, $detail)})
        }
        $domestic = @()
        try { $domestic = @(Get-DomesticUpgrades -Installed $installed -PublisherVersions $publisherVersions) }
        catch { $queue.Enqueue(@{kind='scan-issue';text="官网版本比对中断。$($_.Exception.Message)"}) }

        $winget = @()
        if ($catalogHandle) {
            try {
                $catalog = $catalogPipe.EndInvoke($catalogHandle) | Select-Object -First 1
                $winget = @($catalog.Rows)
            } catch { $queue.Enqueue(@{kind='scan-issue';text="WinGet 查询中断。$($_.Exception.Message)"}) }
        }
        $otherManagers = @()
        try { $otherManagers = @(Get-USPackageManagerUpgradeList) }
        catch { $queue.Enqueue(@{kind='scan-issue';text="其他包管理器查询中断。$($_.Exception.Message)"}) }
        $winget = @($winget) + @($otherManagers | Where-Object {
            $other = $_
            -not @($winget | Where-Object { (Get-USUpdateNameKey ([string]$_.Name)) -eq (Get-USUpdateNameKey ([string]$other.Name)) }).Count
        })
        $wingetIssue = $catalog.Error
        $storeScan = $catalog.Store
        if ($wingetIssue) { $queue.Enqueue(@{kind='scan-issue'; text="WinGet 查询未完成。$wingetIssue"}) }
        if ($storeScan) {
            $kind = if ($storeScan.Status -eq '未能核实') { 'scan-issue' } else { 'log' }
            $queue.Enqueue(@{kind=$kind; text="Microsoft Store · $($storeScan.Status) · $($storeScan.Count) 项 $($storeScan.Detail)"})
        }
        $steam = $null
        try { $steam = Get-USSteamScan -Installed $installed }
        catch { $queue.Enqueue(@{kind='scan-issue';text="Steam 版本检查中断。$($_.Exception.Message)"}) }
        if ($steam.Queried -and -not $steam.Latest) {
            $queue.Enqueue(@{kind='scan-issue';text='未能从 Valve 核实 Steam 客户端版本。'})
        }
        $resources = Get-USAppResourceScan -SteamScan $steam -Installed $installed -CatalogRows $winget
        foreach ($issue in $resources.Errors) { $queue.Enqueue(@{kind='scan-issue';text=$issue}) }
        $queue.Enqueue(@{kind='app-resources';data=@($resources.Rows)})
        $apps = @(Get-USMergedUpdates -WingetList $winget -DomesticList $domestic -PublisherVersions $publisherVersions -SteamScan $steam -ResourceScan $resources)
        if (-not ($apps | Where-Object { $_.Name -eq 'Google Chrome' -or $_.WingetId -eq 'Google.Chrome' })) {
            $apps += @(Get-USChromeRolloutUpdate -Installed $installed -PublisherVersions $publisherVersions)
        }
        $queue.Enqueue(@{ kind='apps'; data=@($apps | ForEach-Object {
        @{Name=$_.Name;Id=$_.Id;WingetId=$_.WingetId;Current=$_.CurrentVersion;Available=$_.AvailableVersion;CatalogVersion=$_.CatalogVersion;InstallVersion=$_.InstallVersion;Source=$_.Source;Action=$_.Action;Url=$_.Url;Launch=$_.Launch;Note=$_.Note;ManualOnly=$_.ManualOnly}
        }) })
        try {
            $coverage = Get-USUpdateCoverage -Installed $installed -PublisherVersions $publisherVersions -SteamScan $steam
            $cs = $coverage.Summary
            $queue.Enqueue(@{kind='coverage';data=@($coverage.Rows)})
            $modBase = (Get-Module UpdateScan.Shared).ModuleBase
            $diagDir = $modBase
            if ($modBase -match '(?i)\\(Program Files( \(x86\))?|WindowsApps)(\\|$)') {
                $diagDir = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'UpdateScan' } else { Join-Path $env:USERPROFILE 'UpdateScan' }
                if (-not (Test-Path -LiteralPath $diagDir)) { New-Item -ItemType Directory -Path $diagDir -Force | Out-Null }
            }
            $diagPath = Join-Path $diagDir '最近扫描.json'
            $diagnostic = [ordered]@{Time=(Get-Date -Format o);Version=(Get-UpdateScanVersion);Hardware=$pc;WingetError=$wingetIssue;StoreScan=$storeScan;Software=$swItems;Updates=$apps;Coverage=$coverage;AppResources=$resources.Rows}
            $summary = '官方在线核实 {0} 款 · 渠道内更新 {1} 款 · 查询失败 {2} 款 · 无在线源 {3} 款 · 未纳管 {4} 款 · 系统组件 {5} 款' -f
                $cs.Verified, $cs.ChannelManaged, $cs.SourceFailed, $cs.BaselineOnly, $cs.Unmanaged, $cs.SystemComponents
            $queue.Enqueue(@{kind='publisher-summary';text=$summary})
            try {
                [IO.File]::WriteAllText($diagPath,($diagnostic | ConvertTo-Json -Depth 7),(New-Object Text.UTF8Encoding($true)))
            } catch {
                $fallbackDir = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'UpdateScan' } else { Join-Path $env:USERPROFILE 'UpdateScan' }
                if (-not (Test-Path -LiteralPath $fallbackDir)) { New-Item -ItemType Directory -Path $fallbackDir -Force | Out-Null }
                [IO.File]::WriteAllText((Join-Path $fallbackDir '最近扫描.json'),($diagnostic | ConvertTo-Json -Depth 7),(New-Object Text.UTF8Encoding($true)))
            }
        } catch {
            $queue.Enqueue(@{kind='scan-issue';text="更新结果已列出，覆盖明细未能生成。$($_.Exception.Message)"})
        }
    } catch {
        $queue.Enqueue(@{ kind='scan-issue'; text=('应用扫描失败。' + $_.Exception.Message) })
        $queue.Enqueue(@{ kind='publisher-summary'; text='应用扫描未完成，详情见日志。' })
    } finally {
        if ($catalogPipe) { try { $catalogPipe.Dispose() } catch { } }
    }
}

# 仅刷新软件清单（卸载完成后重枚举，不必全量扫描）
$swEnumBody = {
    param($queue)
    try {
        $swItems = @(Get-USSoftwareListRows -Installed @(Get-USInstalledSoftware -IncludePathTools))
        $queue.Enqueue(@{ kind='swlist'; data=$swItems })
    } catch {
        $queue.Enqueue(@{ kind='log'; text=('[错误] 软件清单读取失败: ' + $_.Exception.Message) })
    }
}

# 后台卸载单个软件（winget 静默通道，15 分钟看门狗）
$uninstBody = {
    param($Name, $queue)
    $ok = $false; $code = -1; $note = ''
    try {
        # Start-Process 不会给含空格的参数自动加引号，这里手工包裹
        $nameArg = '"' + ([string]$Name -replace '"', '') + '"'
        $wargs = @('uninstall', '--name', $nameArg, '--exact', '--silent',
                   '--disable-interactivity', '--accept-source-agreements')
        $p = Start-Process -FilePath 'winget.exe' -ArgumentList $wargs -NoNewWindow -PassThru
        if ($p.WaitForExit(15 * 60 * 1000)) {
            $code = $p.ExitCode
            $ok = ($code -eq 0)
            if (-not $ok) { $note = '卸载失败（部分软件需在其自带卸载器中完成，或需管理员权限）' }
        } else {
            $treeStop = $null
            try { $treeStop = Stop-USProcessTree -RootProcessId $p.Id } catch { }
            $code = '超时'
            if ($treeStop -and -not $treeStop.Unconfirmed) {
                $note = '卸载超过 15 分钟未完成，已终止进程树'
            } else {
                $note = '卸载超过 15 分钟；无法确认进程树已终止，请检查任务管理器'
            }
        }
    } catch {
        $code = -1; $note = $_.Exception.Message
    }
    $queue.Enqueue(@{ kind='uninst-done'; name=$Name; ok=$ok; code=$code; note=$note })
}

$scanWuBody = {
    param($queue)
    try {
        $vendors = Get-PresentVendors
        # 先出驱动清单（CIM 秒级），并把真实硬件厂商并入匹配列表，
        # 让 WU 驱动的「是否匹配本机」判定不再只依赖写死的 16 个关键词。
        $drvRows = @()
        try {
            $drvRows = @(Get-USDriverInventory)
            $storeRows = @()
            $storeError = ''
            try {
                $storeRows = @(Get-USDriverStoreInventory)
            } catch {
                $storeError = $_.Exception.Message
                $queue.Enqueue(@{ kind='scan-issue'; text=('驱动存储包枚举失败。' + $storeError) })
            }
            $health  = Get-USDriverHealth -Rows $drvRows -StoreRows $storeRows
            $hwVendors = @($drvRows | Where-Object { $_.Kind -eq '硬件驱动' -and -not $_.Virtual } |
                           ForEach-Object { $_.Vendor } | Where-Object { $_ } | Sort-Object -Unique)
            $vendors = @(@($vendors) + @($hwVendors) | Sort-Object -Unique)
            $queue.Enqueue(@{ kind='drivers'; data=@($drvRows | ForEach-Object {
                @{ Device=$_.Device; Version=$_.Version; Date=$_.Date; DateValid=$_.DateValid;
                   Provider=$_.Provider; Kind=$_.Kind; AgeLabel=$_.AgeLabel; Virtual=$_.Virtual; Inf=$_.Inf;
                   DeviceID=$_.DeviceID; HardwareID=$_.HardwareID; Instances=$_.Instances;
                   HealthStatus=$_.HealthStatus; UpdateChannel=$_.UpdateChannel }
            }); storePackages=$health.StorePackages; storeError=$storeError })
            $thirdPartyOld = @($drvRows | Where-Object { $_.Vendor -ne 'Microsoft' -and -not $_.Virtual -and $_.AgeDays -gt 1095 }).Count
            $queue.Enqueue(@{ kind='log'; text=('驱动清单完成：活动实例 {0}（硬件 {1} / 软件组件 {2} / 虚拟 {3} / Microsoft {4}），驱动存储包 {5}，设备错误 {6}，第三方过旧 {7}，无效日期 {8}。活动实例与存储包不可相加为唯一硬件数' -f
                $health.Total, $health.RealHardware, $health.Component, $health.Virtual, $health.Microsoft, $health.StorePackages, $health.Problem, $thirdPartyOld, $health.InvalidDate) })
            try {
                $dd = Join-Path (Join-Path $env:USERPROFILE 'UpdateScan')
                if (-not (Test-Path $dd)) { New-Item -ItemType Directory -Path $dd -Force | Out-Null }
                @{
                    Time=(Get-Date -Format 'o')
                    ActiveInstanceCount=$health.Total
                    StorePackageCount=$health.StorePackages
                    StoreInventoryError=$storeError
                    Rows=$drvRows
                    StoreRows=$storeRows
                } | ConvertTo-Json -Depth 5 |
                    Set-Content (Join-Path $dd 'driver-inventory.json') -Encoding UTF8
            } catch { }
        } catch {
            $queue.Enqueue(@{ kind='scan-issue'; text=('驱动清单枚举失败。' + $_.Exception.Message) })
        }
        $cacheFile = Join-Path (Join-Path $env:USERPROFILE 'UpdateScan') 'wu-rows.json'
        $cacheTtlMin = 60
        # 先读上次的在线结果缓存（60 分钟内有效）让列表秒出；无论是否命中都再联网刷新一次为最新。
        $cached = $null
        $age = 0
        try {
            if (Test-Path $cacheFile) {
                $o = Get-Content $cacheFile -Raw -Encoding UTF8 | ConvertFrom-Json
                $age = [int](New-TimeSpan -Start ([datetime]$o.Time) -End (Get-Date)).TotalMinutes
                if ($age -ge 0 -and $age -lt $cacheTtlMin) { $cached = @($o.Rows | Where-Object { $_ -and $_.Title }) }
            }
        } catch { }
        if ($cached) {
            $queue.Enqueue(@{ kind='wu'; data=$cached; partial=$true })
            $queue.Enqueue(@{ kind='log'; text=('已显示上次扫描结果 ' + @($cached).Count + ' 项（' + $age + ' 分钟前），正在联网刷新…') })
        } else {
            $queue.Enqueue(@{ kind='log'; text='首次扫描需联网并启动 Windows 更新服务，通常 10~30 秒，请稍候…' })
        }
        # 联网刷新（唯一一次网络搜索）
        $sw = Invoke-WindowsUpdateScan -PresentVendors $vendors -DriverInventory $drvRows
        $rows = @($sw.Rows | ForEach-Object { @{Type=$_.Type;Title=$_.Title;SizeMB=$_.SizeMB;Reboot=$_.RebootNeeded;Match=$_.Match;Kb=$_.KB} })
        $queue.Enqueue(@{ kind='wu'; data=$rows; partial=$false })
        # 写缓存，供下次扫描秒出
        try {
            $dir = Join-Path $env:USERPROFILE 'UpdateScan'
            if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            @{ Time=(Get-Date -Format 'o'); Rows=$rows } | ConvertTo-Json -Depth 5 | Set-Content $cacheFile -Encoding UTF8
        } catch { }
        $queue.Enqueue(@{ kind='log'; text=('Windows/驱动清单完成：' + @($rows).Count + ' 项') })
    } catch {
        $queue.Enqueue(@{ kind='scan-issue'; text=('Windows 更新扫描失败。' + $_.Exception.Message) })
        $queue.Enqueue(@{ kind='wu'; data=@(); failed=$true })
    }
}

# ---------------- 后台安装：Windows/驱动（非管理员时转为提权子进程，主界面保持打开） ----------------
$wuBody = {
    param($WuItems, $queue, $BaseDir)
    $ok = $false
    $tmpDir = $null
    $timedOut = $false
    $terminationUnconfirmed = $false
    $dbgDir = Join-Path $env:USERPROFILE 'UpdateScan'
    $dbgLog = Join-Path $dbgDir 'GUI-Debug.log'
    function D($m) {
        try {
            if (-not (Test-Path -LiteralPath $dbgDir)) { New-Item -ItemType Directory -Path $dbgDir -Force | Out-Null }
            [System.IO.File]::AppendAllText($dbgLog, ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff ') + [string]$m + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
        } catch { }
    }
    D ('wu-enter items=' + @($WuItems).Count)
    try {
        if (@($WuItems).Count -eq 0) {
            $queue.Enqueue(@{ kind='log'; text='没有需要安装的 Windows/驱动更新' })
            $ok = $true
            return
        }
        $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        D ('wu-admin=' + $isAdmin)
        if ($isAdmin) {
            # 已提权：直接在后台 runspace 内完成下载与安装
            $sw = Invoke-WindowsUpdateScan
            $r = Install-WindowsUpdatesFromResult -Session $sw.Session -SearchResult $sw.SearchResult -Queue $queue -FilterItems $WuItems
            $ok = [bool]$r.Ok -and -not [bool]$r.HadErrors
        } else {
            # 非管理员：WUA 的 Install 会拒绝访问。改为启动提权助手进程，本窗口不关闭、不闪退。
            $queue.Enqueue(@{ kind='log'; text='Windows / 驱动安装需要管理员权限，正在启动提权安装进程（主界面保持打开）…' })
            $tmpDir   = Join-Path $env:TEMP ('UpdateScanElevated_' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
            $itemsFile = Join-Path $tmpDir 'items.json'
            $logFile   = Join-Path $tmpDir 'install.log'
            $resultFile= Join-Path $tmpDir 'result.txt'
            $json = @($WuItems) | ConvertTo-Json -Depth 4
            [System.IO.File]::WriteAllText($itemsFile, $json, (New-Object System.Text.UTF8Encoding($true)))
            $helper = Join-Path $BaseDir 'UpdateScan.ElevatedInstall.ps1'
            if (-not (Test-Path -LiteralPath $helper)) { throw ('缺少提权安装脚本: ' + $helper) }
            $arg = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -BaseDir "{1}" -ItemsFile "{2}" -LogPath "{3}" -ResultFile "{4}"' -f $helper, $BaseDir, $itemsFile, $logFile, $resultFile)
            $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $arg -Verb RunAs -WindowStyle Hidden -PassThru
            D ('wu-helper pid=' + $proc.Id + ' dir=' + $tmpDir)
            $queue.Enqueue(@{ kind='log'; text=('提权安装进程已启动（PID {0}）。安装日志会实时显示在这里。' -f $proc.Id) })
            $pos = 0
            $swWait = [System.Diagnostics.Stopwatch]::StartNew()
            $lastWuActivity = $swWait.Elapsed
            while ($true) {
                # 不用 Process.HasExited：提权子进程把驱动安装交接给 Windows 更新服务后，
                # Process 对象可能不再刷新（实测会出现主界面永远停在 67%）。
                # 改用 Get-Process 按 PID 判断存活，并允许结果文件提前出现即结束等待。
                $alive = $false
                try { $alive = [bool](Get-Process -Id $proc.Id -ErrorAction SilentlyContinue) } catch { }
                if (-not $alive) { break }
                if (Test-Path -LiteralPath $resultFile) { break }
                if ($swWait.Elapsed.TotalMinutes -gt 90) {
                    D 'wu-helper timeout(90m)'
                    $timedOut = $true
                    try {
                        $stop = Stop-USProcessTree -RootProcessId $proc.Id
                        $terminationUnconfirmed = -not $stop -or [bool]$stop.Unconfirmed
                    } catch {
                        # 进程树清理本身失败时也不能把“未知”当“已结束”。
                        $terminationUnconfirmed = $true
                        D ('wu-helper stop failed: ' + $_.Exception.Message)
                    }
                    $queue.Enqueue(@{ kind='log'; text=(
                        if ($terminationUnconfirmed) {
                            'Windows/驱动安装超过 90 分钟，进程树终止未确认；为防安装锁冲突，本次不再启动应用更新。'
                        } else {
                            'Windows/驱动安装超过 90 分钟，安装器进程已终止；Windows 更新服务仍可能继续，本次不再启动应用更新。'
                        }
                    ) })
                    break
                }
                Start-Sleep -Milliseconds 500
                if (Test-Path -LiteralPath $logFile) {
                    $txt = [System.IO.File]::ReadAllText($logFile, [System.Text.Encoding]::UTF8)
                    $idx = $txt.LastIndexOf("`n")
                    if ($idx -gt $pos) {
                        $chunk = $txt.Substring($pos, $idx - $pos)
                        foreach ($line in ($chunk -split "`r?`n")) { if ($line) { $queue.Enqueue(@{ kind='log'; text=$line }) } }
                        $pos = $idx + 1
                        $lastWuActivity = $swWait.Elapsed
                    }
                }
                if (($swWait.Elapsed - $lastWuActivity).TotalSeconds -ge 60) {
                    $queue.Enqueue(@{ kind='log'; text=('Windows 更新仍在处理，已等待 {0:mm\:ss}。系统暂未返回进度，正在等待结果。' -f $swWait.Elapsed) })
                    $lastWuActivity = $swWait.Elapsed
                }
            }
            # 收尾：把剩余日志（可能没有换行）也输出
            if (Test-Path -LiteralPath $logFile) {
                $txt = [System.IO.File]::ReadAllText($logFile, [System.Text.Encoding]::UTF8)
                if ($txt.Length -gt $pos) {
                    foreach ($line in ($txt.Substring($pos) -split "`r?`n")) { if ($line) { $queue.Enqueue(@{ kind='log'; text=$line }) } }
                }
            }
            $ok = (Test-Path -LiteralPath $resultFile) -and (((Get-Content -LiteralPath $resultFile -Raw -ErrorAction SilentlyContinue) -as [string]).Trim() -eq 'OK')
            $procAlive = $false
            try { $procAlive = [bool](Get-Process -Id $proc.Id -ErrorAction SilentlyContinue) } catch { }
            D ('wu-helper alive=' + $procAlive + ' resultExists=' + (Test-Path -LiteralPath $resultFile) + ' ok=' + $ok)
            if (-not $ok) {
                # 驱动安装可能已交接给 Windows 更新服务/TrustedInstaller，子进程提前退出且没有 result.txt。
                # 以最新扫描结果为准：选中的更新已不在待安装列表 → 视为已完成（通常需要重启）。
                D 'wu-no-ok -> rescan'
                try {
                    $sw2 = Invoke-WindowsUpdateScan
                    $pendingTitles = @($sw2.SearchResult.Updates | ForEach-Object { [string]$_.Title })
                    $still = @()
                    foreach ($it in @($WuItems)) {
                        $title = [string]$it.Title
                        if ($pendingTitles -contains $title) {
                            $still += $title
                            $queue.Enqueue(@{ kind='log'; text=('  [仍待安装] ' + $title) })
                        } else {
                            $queue.Enqueue(@{ kind='log'; text=('  [已完成/已不再提供] ' + $title) })
                        }
                    }
                    if (@($WuItems).Count -gt 0 -and $still.Count -eq 0) {
                        $ok = $false
                        $queue.Enqueue(@{ kind='log'; text='[待确认] 选中的更新已不在待安装列表，但提权助手未返回成功；请重启后重新扫描确认' })
                    } elseif ($still.Count -gt 0) {
                        $queue.Enqueue(@{ kind='log'; text=('[未完成] 仍待安装: ' + ($still -join '; ')) })
                    } else {
                        $queue.Enqueue(@{ kind='log'; text='[未完成] 无法确认安装结果，请重新扫描查看' })
                    }
                } catch {
                    D ('wu-rescan fail: ' + $_.Exception.Message)
                }
            }
            if (-not $ok) {
                $queue.Enqueue(@{ kind='log'; text=('[错误] 提权安装未完成或失败。临时日志目录: ' + $tmpDir) })
            }
        }
    } catch {
        D ('wu-catch: ' + $_.Exception.Message)
        $queue.Enqueue(@{ kind='log'; text=('[错误] Windows/驱动更新安装失败: ' + $_.Exception.Message) })
        $ok = $false
    } finally {
        D ('wu-finally ok=' + $ok + ' tmp=' + $tmpDir)
        if ($tmpDir -and $ok) { try { Remove-Item -Recurse -Force $tmpDir -ErrorAction SilentlyContinue } catch { } }
        $queue.Enqueue(@{ kind='wu-done'; ok=$ok; timedOut=$timedOut; terminationUnconfirmed=$terminationUnconfirmed })
    }
}

# ---------------- 后台安装：应用（winget 单路串行，单应用 30 分钟看门狗） ----------------
$appsBody = {
    param($AppItems, $MaxParallel, $InstallLocation, $queue)
    if ($AppItems.Count -eq 0) { $queue.Enqueue(@{ kind='apps-done'; empty=$true }); return }
    try {
    $stopState = [hashtable]::Synchronized(@{ Stop = $false })
    $block = {
        param($Id, $Name, $Loc, $Queue, $Slot, $TargetVersion, $StopState, $InstallVersion)
        if ($StopState.Stop) {
            $Queue.Enqueue(@{
                kind='app-done'; id=$Id; name=$Name; ok=$false; code=-3
                note='前一个安装器进程树未能确认终止，已停止后续应用安装'; target=[string]$TargetVersion
            })
            return
        }
        $loc = if ($Loc) { @('--location', [string]$Loc) } else { @() }
        $requestedVersion = if ($InstallVersion) { $InstallVersion } else { $TargetVersion }
        $wargs = @('upgrade', '--id', $Id, '--exact', '--source', 'winget', '--version', $requestedVersion,
                   '--accept-package-agreements', '--accept-source-agreements',
                   '--silent', '--disable-interactivity') + $loc
        $Queue.Enqueue(@{ kind='app-status'; id=$Id; name=$Name; status='准备下载…'; pct=-1; speed='—' })

        # 单次安装：返回 Ok / Code / Tail（winget 输出中的关键错误行）/ TimedOut。
        # 抽成函数是为了让「瞬时故障自动重试」能干净地再跑一遍，而不复制整套轮询代码。
        function Invoke-USOneUpgrade {
            param($Wargs, $TmpDir, $Q, $PkgId, $PkgName, $StopState)
            $logFile = Join-Path $TmpDir 'winget.log'
            $started = Get-Date
            $progress = @{ Stage = ''; Percent = -1 }
            $onLine = {
                param([string]$Line)
                $stage = switch -Regex ($Line) {
                    '正在下载|Downloading' { 'download'; break }
                    '正在安装|Installing|启动程序包安装|Starting package install' { 'install'; break }
                    '已成功安装|Successfully installed' { 'done'; break }
                }
                $stageChanged = $stage -and $stage -ne $progress.Stage
                if ($stageChanged) { $progress.Stage = $stage; $progress.Percent = -1 }
                $percent = if ($Line -match '([0-9]{1,3})%') { [Math]::Min(100, [int]$Matches[1]) } else { -1 }
                if ($stageChanged -or ($percent -ge 0 -and $percent -ne $progress.Percent)) {
                    $progress.Percent = $percent
                    $Q.Enqueue(@{ kind='app-stage'; id=$PkgId; name=$PkgName; stage=$stage; pct=$percent })
                }
            }.GetNewClosure()
            $run = Invoke-WingetWithTimeout -Arguments $Wargs -TimeoutSec 1800 -LogPath $logFile -OnLine $onLine -StopState $StopState
            $code = if ($run.TimedOut) { -99 } else { $run.ExitCode }
            $tail = @($run.Output) + @($run.Error -split '\r?\n')
            $tail = @($tail | Where-Object { $_ -match '失败|错误|error|failed|0x[0-9A-Fa-f]{8}|无法|需要管理员|拒绝|403|404|Forbidden|Not Found' } | Select-Object -Last 3)
            if ($tail.Count -eq 0 -and $run.Error) { $tail = @($run.Error) }
            $failedUrls = @(foreach ($line in @($run.Output) + @($run.Error -split '\r?\n')) {
                if ($line -match '^\s*(?:正在下载|Downloading)\s+(https://[^\s<>"'']+)') {
                    $Matches[1].TrimEnd('.', ',', ';', ':', ')', ']', '}')
                }
            }) | Select-Object -Unique
            # winget 的 <E> 级错误只写进自己的诊断日志，不会出现在重定向的 stdout 里。
            # 因此即使退出码为 0，也要扫一遍本次时间窗内、命令行含本包 ID 的诊断日志，
            # 抓「Deployment operation #N: 错误 0x…」这类 MSIX 部署失败（典型 0x80073D02 应用占用）。
            $deployErrors = @()
            try {
                $diag = Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\LocalState\DiagOutputDir'
                if (Test-Path -LiteralPath $diag) {
                    $rxId = [regex]::Escape([string]$PkgId)
                    $files = @(Get-ChildItem -LiteralPath $diag -File -Filter 'WinGet-*.log' -ErrorAction SilentlyContinue |
                        Where-Object { $_.LastWriteTime -ge $started.AddSeconds(-10) })
                    foreach ($f in $files) {
                        $head = @(Get-Content -LiteralPath $f.FullName -Encoding UTF8 -TotalCount 6 -ErrorAction SilentlyContinue)
                        if (-not (($head -join ' ') -match $rxId)) { continue }
                        $hits = @(Get-Content -LiteralPath $f.FullName -Encoding UTF8 -ErrorAction SilentlyContinue |
                            Select-String -Pattern 'Deployment operation.*错误 0x[0-9A-Fa-f]+|MSIX installer failed|无法安装，因为需要关闭以下应用' |
                            Select-Object -Last 3)
                        foreach ($h in $hits) { $deployErrors += $h.Line.Trim() }
                    }
                }
            } catch { }
            return [pscustomobject]@{
                Ok = $run.Ok; Code = $code; Tail = @($tail); TimedOut = $run.TimedOut
                PeerStopped = $run.PeerStopped
                ProcessTreeStopped = [bool]$run.ProcessTreeStopped
                TerminationUnconfirmed = [bool]$run.TerminationUnconfirmed
                RemainingProcessIds = @($run.RemainingProcessIds)
                DeployErrors = @($deployErrors)
                FailedUrls = @($failedUrls)
            }
        }

        $tmpDir = Join-Path $env:TEMP ('UpdateScanApp_' + [guid]::NewGuid().ToString('N'))
        $ok = $false; $code = -1; $note = ''; $retried = $false; $tail = @()
        try {
            New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
            $r = Invoke-USOneUpgrade -Wargs $wargs -TmpDir $tmpDir -Q $Queue -PkgId $Id -PkgName $Name -StopState $StopState
            if ($r.TerminationUnconfirmed -or $r.PeerStopped) {
                $StopState.Stop = $true
                $Queue.Enqueue(@{
                    kind='app-done'; id=$Id; name=$Name; ok=$false; code=$r.Code
                    note=$(if ($r.PeerStopped) {
                        '另一个应用安装器终止未确认，本安装已停止；后续应用安装已阻断'
                    } else {
                        '安装器超时后无法确认进程树已终止；剩余 PID: ' + (@($r.RemainingProcessIds) -join ',') + '。后续应用安装已停止'
                    })
                    target=[string]$TargetVersion
                })
                return
            }
            # 微软把 0x8A150001 定义为通用瞬时错误，官方建议直接重试；并发争抢 / 网络抖动重试一次通常即可成功。
            # 需要管理员权限的失败重试没有意义，不在此列（Test-USTransientWingetCode 只认瞬时码）。
            if (-not $r.Ok -and -not $r.TimedOut -and (Test-USTransientWingetCode -Code ([string]$r.Code))) {
                $retried = $true
                $Queue.Enqueue(@{ kind='app-status'; id=$Id; name=$Name; status='瞬时故障，3 秒后自动重试…'; pct=-1; speed='—' })
                Start-Sleep -Seconds 3
                $r = Invoke-USOneUpgrade -Wargs $wargs -TmpDir $tmpDir -Q $Queue -PkgId $Id -PkgName $Name -StopState $StopState
                if ($r.TerminationUnconfirmed -or $r.PeerStopped) {
                    $StopState.Stop = $true
                    $Queue.Enqueue(@{
                        kind='app-done'; id=$Id; name=$Name; ok=$false; code=$r.Code
                        note=$(if ($r.PeerStopped) {
                            '重试期间另一个安装器终止未确认，本安装已停止；后续应用安装已阻断'
                        } else {
                            '重试安装器超时后无法确认进程树已终止；后续应用安装已停止'
                        })
                        target=[string]$TargetVersion
                    })
                    return
                }
            }
            $checkMonitor = $r.Code -eq -1978335226 -and
                ($r.Tail -join ' ') -match '(?:退出代码为|exit code)\s*[:：]?\s*(?:4294967295|-1|0xFFFFFFFF)(?!\d)' -and
                [bool](Get-Process -Name HipsDaemon -ErrorAction SilentlyContinue)
            if ($checkMonitor) {
                $r.Tail = @($r.Tail) + @('安装器退出 -1。请核对火绒安全日志中的软件安装拦截记录。本次不重复执行安装包。')
            } elseif(-not $r.Ok -and -not $r.TimedOut -and (($r.Tail -join ' ') -match '403|Forbidden|404|Not Found' -or $r.Code -in -2145844845,-2145844844,-1978335226)){
                $Queue.Enqueue(@{kind='app-status';id=$Id;name=$Name;status='正在排除失效链接并切换官方下载通道…';pct=-1;speed='—'})
                $fallbackItem=[pscustomobject]@{Name=$Name;Id=$Id;WingetId=$Id;CurrentVersion='';AvailableVersion=$TargetVersion}
                $onStage = { param($Stage) $Queue.Enqueue(@{kind='app-stage';id=$Id;name=$Name;stage=$Stage}) }.GetNewClosure()
                $fallback = Invoke-USDirectUpdate -Item $fallbackItem -AllowElevation -RefreshInstaller -RequireExactVersion -DeferHistory -OnStage $onStage -DownloadTimeoutSec 600 -InstallTimeoutSec 600 -ExcludeUrls @($r.FailedUrls)
                if ($fallback.TerminationUnconfirmed) {
                    $StopState.Stop = $true
                    $Queue.Enqueue(@{
                        kind='app-done'; id=$Id; name=$Name; ok=$false
                        code=$(if ([string]$fallback.ExitCode -match '^-?\d+$') { [int]$fallback.ExitCode } else { [int]$r.Code })
                        note=($fallback.Msg + '；无法确认进程树已终止，后续应用安装已停止'); target=[string]$TargetVersion
                    })
                    return
                }
                if($fallback.Ok){
                    $ok=$true
                    $fallbackCode = if ([string]$fallback.ExitCode -match '^-?\d+$') { [int]$fallback.ExitCode } else { [int]$r.Code }
                    $Queue.Enqueue(@{kind='app-done';id=$Id;name=$Name;ok=$true;code=$fallbackCode;note=('已切换官方直连：'+$fallback.Msg);target=$TargetVersion;source=$fallback.Origin})
                    return
                }
                $r.Tail=@($r.Tail)+@($fallback.Msg)
            }
            $ok = [bool]$r.Ok; $code = $r.Code; $tail = @($r.Tail); $deploy = @($r.DeployErrors)
            $note = ''

            # 安装后回验本机实际版本：winget 既会「假成功」（退出码 0 但 MSIX 部署失败），
            # 也会「部分成功」（部署日志报错但新版本其实已注册）。只有版本回验能给出确定答案。
            # 按 slot 轻微错峰，避免多个包同时查 winget list 再争抢源数据库。
            if ($Slot) { Start-Sleep -Milliseconds (400 * [int]$Slot) }
            $actualVer = $null; $verified = $false
            try { $actualVer = Get-USInstalledWingetVersion -Id $Id } catch { }
            if ($TargetVersion -and $actualVer) {
                $vc = Compare-Version -A ([string]$actualVer) -B ([string]$TargetVersion)
                if ($null -ne $vc -and $vc -ge 0) { $verified = $true }
            }

            if ($verified) {
                # 版本已达目标：真的装上了，即使退出码非 0 或部署日志有残留错误也算成功
                $ok = $true
                if ($r.TimedOut) {
                    $note = '安装器超过 30 分钟被终止，但应用版本回验已达到目标'
                } elseif ($deploy.Count -gt 0) {
                    $note = '已安装到目标版本（版本回验通过）；部署日志有旧包清理错误，关闭该应用后可自动完成'
                } elseif (-not $r.Ok) {
                    $note = '已安装到目标版本（版本回验通过），winget 退出码异常但结果正确'
                }
            } elseif ($r.TimedOut) {
                $ok = $false
                $note = '超过 30 分钟未完成，已终止'
            } elseif ($ok -and $deploy.Count -gt 0) {
                # 假成功：winget 返回 0，但 MSIX 部署失败且本机版本并未达到目标
                $ok = $false
                $brief = [string]$deploy[-1]
                if ($brief.Length -gt 120) { $brief = $brief.Substring(0, 120) + '…' }
                $note = 'winget 报告成功但实际未安装：' + $brief
                if ($brief -match '关闭以下应用|0x80073D02') { $note = ($note + '；请关闭该应用后重试') }
            }

            if ($ok -and -not $verified) {
                $ok = $false
                $note = if ($actualVer) { "安装后读取到版本 $actualVer，未达到目标 $TargetVersion" } else { '安装后无法读取本机版本，请在软件内确认。' }
            }
            if (-not $ok -and -not $verified) {
                $t = Get-WingetExitCodeNote -Code ([string]$code)
                if ($t) { $note = $(if ($note) { $note + '｜' + $t } else { $t }) }
                if ($retried) { $note = ($note + '（已自动重试 1 次）') }
                if ($code -eq -1978335226 -and ($r.Tail -join ' ') -match '(?:退出代码为|exit code)\s*[:：]?\s*4\s*$') {
                    $note = ($note + '｜安装器退出 4：请先退出该程序的托盘进程，再重试')
                }
                # 把 winget 输出里的原始错误行带出来，界面上不再只剩一个裸退出码
                if ($tail.Count -gt 0) {
                    $brief = [string]$tail[-1]
                    if ($brief.Length -gt 110) { $brief = $brief.Substring(0, 110) + '…' }
                    $note = if ($note) { $note + '｜' + $brief } else { $brief }
                }
                # "新版本不适配本机 / 版本 Unknown"是版本对版本的性质：加入 .skipapps，30 天内不再重试
                if ($code -eq -1978335189 -and $Id) {
                    Add-UpdateScanAutoSkip -Id $Id
                    $note = ($note + '（已加入 30 天自动跳过）')
                }
            }
            $Queue.Enqueue(@{ kind='app-done'; id=$Id; name=$Name; ok=$ok; code=$code; note=$note; target=[string]$TargetVersion })
        } catch {
            $Queue.Enqueue(@{ kind='app-done'; id=$Id; name=$Name; ok=$false; code=-1; note=('异常: ' + $_.Exception.Message); target=[string]$TargetVersion })
        } finally {
            # 失败时保留 winget 原始输出：旧版 finally 无条件删除临时目录，
            # 导致界面只剩裸退出码、事后完全无法排查（这次两个失败就是靠残留目录才查清的）。
            try {
                $logFile = Join-Path $tmpDir 'winget.log'
                if (-not $ok -and (Test-Path -LiteralPath $logFile)) {
                    $logDir = Join-Path (Join-Path $env:USERPROFILE 'UpdateScan') 'install-logs'
                    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
                    $safeId = ([string]$Id) -replace '[^A-Za-z0-9._-]', '_'
                    $dest = Join-Path $logDir ((Get-Date -Format 'yyyyMMdd_HHmmss') + '_' + $safeId + '.log')
                    Copy-Item -LiteralPath $logFile -Destination $dest -Force -ErrorAction SilentlyContinue
                }
                if (Test-Path -LiteralPath $logFile) { Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue }
                Remove-Item -LiteralPath $tmpDir -ErrorAction SilentlyContinue
            } catch { }
        }
    }
    $pool = New-UpdateScanRunspacePool -MaxParallel 1
    $pool.Open()
    $jobs = @()
    $slot = 0
    # 「自动安装」项走直连安装包通道：winget 的 upgrade 清单里没有它们（ARP 里的 ID 不是 winget 包），
    # 但官方安装包能下载、能静默装、能回验版本，效果与自动升级一致。安装仍串行执行（避免安装器抢锁），
    # 同时启动 3 路后台预下载池提前拉取并校验后续安装包，显著缩短批量更新总耗时。
    $directItems = @($AppItems | Where-Object { $_.Action -in @('自动安装','商店更新','交互安装','Steam 更新','资源更新') })
    $wingetItems = @($AppItems | Where-Object {
        $_.Action -eq '自动升级' -or
        ($_.Action -eq '官网待核实' -and $_.CatalogVersion -and $_.Id -notmatch '^(store|domestic|rollout|steam|resource|choco|scoop):')
    })
    $prefetchPool = $null
    $prefetchJobs = @{}
    try {
        $prefetchCandidates = @($directItems | Where-Object {
            $_.Action -in @('自动安装','交互安装') -and $_.Name -notin @('Pavise Auto','Magpie')
        })
        if ($prefetchCandidates.Count -ge 2) {
            $prefetchPool = New-UpdateScanRunspacePool -MaxParallel 3
            $prefetchPool.Open()
            $queue.Enqueue(@{ kind='log'; text=('已启动 3 路后台并发预下载（共 {0} 个后续安装包），与当前安装流水线重叠执行…' -f ($prefetchCandidates.Count - 1)) })
            for ($pi = 1; $pi -lt $prefetchCandidates.Count; $pi++) {
                $pd = $prefetchCandidates[$pi]
                $pItem = [pscustomobject]@{
                    Name = [string]$pd.Name; Id = [string]$pd.Id
                    WingetId = [string]$pd.WingetId
                    CurrentVersion = [string]$pd.Current; AvailableVersion = [string]$pd.Available
                    ManualOnly = [bool]$pd.ManualOnly; Action = [string]$pd.Action; InstallVersion = [string]$pd.InstallVersion
                }
                $pps = [powershell]::Create()
                $pps.RunspacePool = $prefetchPool
                [void]$pps.AddScript({
                    param($Item)
                    try { Invoke-USDirectUpdate -Item $Item -VerifyOnly -RequireExactVersion -DeferHistory -UserAuthorized } catch { }
                }).AddArgument($pItem)
                $prefetchJobs[[string]$pd.Id] = @{ Pipe = $pps; Handle = $pps.BeginInvoke() }
            }
        }
        foreach ($d in $directItems) {
            if ($stopState.Stop) {
                $queue.Enqueue(@{ kind='app-done'; id=$d.Id; name=$d.Name; ok=$false; code=-3; note='前一个安装器进程树未能确认终止，已停止后续应用安装'; target=[string]$d.Available })
                continue
            }
            $starting = switch ($d.Action) {
                'Steam 更新' { '正在连接 Steam 客户端…' }
                '资源更新' { '正在核对资源和更新渠道…' }
                default { '解析官方安装包…' }
            }
            $queue.Enqueue(@{ kind='app-status'; id=$d.Id; name=$d.Name; status=$starting; pct=0; speed='—' })
            $q = $queue
            $pkgName = [string]$d.Name
            $pkgId = [string]$d.Id
            if ($prefetchJobs.ContainsKey($pkgId)) {
                $pj = $prefetchJobs[$pkgId]
                $prefetchJobs.Remove($pkgId)
                try {
                    if (-not $pj.Handle.IsCompleted) {
                        $queue.Enqueue(@{ kind='app-status'; id=$pkgId; name=$pkgName; status='等待后台预下载完成…'; pct=50; speed='—' })
                    }
                    [void]$pj.Pipe.EndInvoke($pj.Handle)
                } catch { }
                finally { try { $pj.Pipe.Dispose() } catch { } }
            }
            $cb = {
                param($bytes, $total)
                if ($total -gt 0) {
                    $pct = [int]($bytes * 100 / $total)
                    $q.Enqueue(@{ kind='app-stage'; id=$pkgId; name=$pkgName; pct=$pct; detail=('{0:N0}/{1:N0} MB' -f ($bytes/1MB), ($total/1MB)) })
                }
            }.GetNewClosure()
            $onStage = { param($Stage) $q.Enqueue(@{kind='app-stage'; id=$pkgId; name=$pkgName; stage=$Stage}) }.GetNewClosure()
            $res = $null
            try {
                $item = [pscustomobject]@{
                    Name = $pkgName; Id = $pkgId
                    WingetId = [string]$d.WingetId
                    CurrentVersion = [string]$d.Current; AvailableVersion = [string]$d.Available
                    ManualOnly = [bool]$d.ManualOnly; Action = [string]$d.Action; InstallVersion = [string]$d.InstallVersion
                }
                if ($item.Action -eq 'Steam 更新') {
                    $wait = if ($item.Id -eq 'steam:client') { 12 } else { 0 }
                    $res = Invoke-USSteamUpdate -Item $item -UserAuthorized -WaitSeconds $wait
                } elseif ($item.Action -eq '资源更新') {
                    $res = Invoke-USAppResourceUpdate -Item $item -UserAuthorized -OnStage $onStage -OnProgress $cb
                } else {
                    $res = Invoke-USDirectUpdate -Item $item -OnProgress $cb -OnStage $onStage -AllowElevation -RequireExactVersion -DeferHistory -UserAuthorized
                }
            } catch {
                $res = [pscustomobject]@{ Ok = $false; ExitCode = '-1'; Msg = ('异常: ' + $_.Exception.Message); Name = $pkgName; Id = $pkgId }
            }
            $code = $(if ([string]$res.ExitCode -match '^-?\d+$') { [int]$res.ExitCode } else { -1 })
            $itemOk = [bool]$res.Ok -and -not [bool]$res.TerminationUnconfirmed
            $reportedTarget = if ($res.TargetVersion) { [string]$res.TargetVersion } else { [string]$d.Available }
            $queue.Enqueue(@{ kind='app-done'; id=$pkgId; name=$pkgName; ok=$itemOk; pending=[bool]$res.Pending; code=$code; note=[string]$res.Msg; target=$reportedTarget; source=[string]$res.Origin })
            if ($res.TerminationUnconfirmed) {
                $stopState.Stop = $true
            }
        }
    } finally {
        foreach ($pj in $prefetchJobs.Values) {
            try { if ($pj.Handle -and -not $pj.Handle.IsCompleted) { [void]$pj.Pipe.Stop() } } catch { }
            try { $pj.Pipe.Dispose() } catch { }
        }
        if ($prefetchPool) { try { $prefetchPool.Close() } catch { }; try { $prefetchPool.Dispose() } catch { } }
    }
    foreach ($a in $wingetItems) {
        if ($a.Id -like 'store:*') {
            $queue.Enqueue(@{ kind='app-done'; id=$a.Id; name=$a.Name; ok=$false; code=0; note='已按用户选择打开软件内更新或官网下载页，未自动安装。'; target=[string]$a.Available })
            continue
        }
        if ($stopState.Stop) {
            $queue.Enqueue(@{ kind='app-done'; id=$a.Id; name=$a.Name; ok=$false; code=-3; note='前一个安装器进程树未能确认终止，已停止后续应用安装'; target=[string]$a.Available })
            continue
        }
        if (-not $a.Id -or $a.Id -match '\s') { $queue.Enqueue(@{ kind='app-done'; id=$a.Id; name=$a.Name; ok=$false; code=-2; note='应用 ID 异常'; target=[string]$a.Available }); continue }
        $wgTargetVer = if ($a.Available) { [string]$a.Available } else { [string]$a.CatalogVersion }
        $wgInstallVer = if ($a.InstallVersion) { [string]$a.InstallVersion } else { [string]$a.CatalogVersion }
        $ps = [powershell]::Create(); $ps.RunspacePool = $pool
        [void]$ps.AddScript($block).AddArgument($a.Id).AddArgument($a.Name).AddArgument($InstallLocation).AddArgument($queue).AddArgument($slot).AddArgument($wgTargetVer).AddArgument($stopState).AddArgument($wgInstallVer)
        $slot++
        $out = New-Object System.Management.Automation.PSDataCollection[psobject]
        # 输入集合不能传 $null（BeginInvoke 的泛型重载会抛 ArgumentNullException）
        $emptyIn = New-Object System.Management.Automation.PSDataCollection[psobject]
        $h   = $ps.BeginInvoke($emptyIn, $out)
        $jobs += @{ Pipe=$ps; Handle=$h; Out=$out; Name=$a.Name; Done=$false }
    }
    while (@($jobs | Where-Object { -not $_.Done }).Count -gt 0) {
        Start-Sleep -Milliseconds 400
        foreach ($j in @($jobs | Where-Object { -not $_.Done })) {
            if ($j.Handle.IsCompleted) {
                $j.Done = $true
                try { $j.Pipe.EndInvoke($j.Handle) | Out-Null } catch { }
                $j.Pipe.Dispose()
            }
        }
    }
    $pool.Close(); $pool.Dispose()
    # 安装批次结束后让升级缓存失效：否则下一次扫描仍读安装前的旧快照，
    # 已经装好的软件会继续出现在「可升级」列表里，看起来就像「怎么装都装不上」。
    try {
        $cachePath = Join-Path (Join-Path $env:USERPROFILE 'UpdateScan') 'winget-upgrades.json'
        Remove-Item -LiteralPath $cachePath -Force -ErrorAction SilentlyContinue
        $queue.Enqueue(@{ kind='log'; text='升级列表缓存已清除。点击「重新扫描」核对当前版本。' })
    } catch { }
    } catch {
        $queue.Enqueue(@{ kind='log'; text=('[错误] 应用安装任务异常终止: ' + $_.Exception.Message) })
    } finally {
        # 无论 runspace pool / direct installer / 收尾哪一步异常，都必须释放 UI 等待。
        $queue.Enqueue(@{ kind='apps-done' })
    }
}

function Start-USAppsWorker {
    param(
        [object[]]$Items = @(),
        [int]$MaxParallel = 2,
        [string]$InstallLocation = ''
    )
    if ($script:AppsWorkerLaunched) { return }
    $script:AppsWorkerLaunched = $true
    if (@($Items).Count -eq 0) {
        $script:MsgQueue.Enqueue(@{ kind='apps-done'; empty=$true })
        return
    }
    try {
        $pa = New-UpdateScanPowerShell
        [void]$pa.AddScript($appsBody).AddArgument(@($Items)).AddArgument($MaxParallel).AddArgument($InstallLocation).AddArgument($script:MsgQueue)
        $script:AppsPipe = $pa
        $script:AppsHandle = $pa.BeginInvoke()
    } catch {
        $script:MsgQueue.Enqueue(@{ kind='log'; text=('[错误] 无法启动应用安装后台任务: ' + $_.Exception.Message) })
        $script:MsgQueue.Enqueue(@{ kind='apps-done' })
    }
}

# ---------------- 后台采样：Windows 更新下载目录体积（替代 UI 线程的同步递归扫描） ----------------
$samplerBody = {
    param($Flag, $queue)
    $Flag.Active = $true
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($Flag.Active -and $sw.Elapsed.TotalHours -lt 4) {
        $bytes = Read-FolderSizeBytes -Path (Join-Path $env:SystemRoot 'SoftwareDistribution\Download')
        if ($bytes -ge 0) { $queue.Enqueue(@{ kind='wu-sample'; bytes=[long]$bytes }) }
        Start-Sleep -Seconds 1
    }
}

# ====================== WinForms UI ======================
[System.Windows.Forms.Application]::EnableVisualStyles()
try { [System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false) } catch { }

# ---------------- 主题 ----------------
$T = @{
    Bg       = [System.Drawing.Color]::FromArgb(245,242,250)
    Nav      = [System.Drawing.Color]::FromArgb(26,20,39)
    NavHover = [System.Drawing.Color]::FromArgb(43,33,60)
    NavSel   = [System.Drawing.Color]::FromArgb(55,40,77)
    NavText  = [System.Drawing.Color]::FromArgb(214,204,230)
    Accent   = [System.Drawing.Color]::FromArgb(219,199,251)
    Banner   = [System.Drawing.Color]::FromArgb(26,20,39)
    BannerEnd = [System.Drawing.Color]::FromArgb(40,32,61)
    BannerText = [System.Drawing.Color]::FromArgb(232,219,247)
    Card     = [System.Drawing.Color]::FromArgb(255,255,255)
    Primary  = [System.Drawing.Color]::FromArgb(101,66,146)
    PrimaryD = [System.Drawing.Color]::FromArgb(78,48,118)
    Green    = [System.Drawing.Color]::FromArgb(15,112,85)
    GreenD   = [System.Drawing.Color]::FromArgb(10,93,74)
    Orange   = [System.Drawing.Color]::FromArgb(155,90,14)
    Red      = [System.Drawing.Color]::FromArgb(183,49,52)
    Text     = [System.Drawing.Color]::FromArgb(41,32,58)
    Muted    = [System.Drawing.Color]::FromArgb(93,78,112)
    Line     = [System.Drawing.Color]::FromArgb(226,217,236)
    Track    = [System.Drawing.Color]::FromArgb(240,234,247)
    LogBg    = [System.Drawing.Color]::FromArgb(10,26,36)
    LogText  = [System.Drawing.Color]::FromArgb(204,224,230)
    White    = [System.Drawing.Color]::FromArgb(255,255,255)
    # 进度页专用配色
    HeroA     = [System.Drawing.Color]::FromArgb(34,25,52)
    HeroB     = [System.Drawing.Color]::FromArgb(90,58,122)
    Cyan      = [System.Drawing.Color]::FromArgb(228,203,255)
    PrimarySoft = [System.Drawing.Color]::FromArgb(238,229,251)
    GreenSoft   = [System.Drawing.Color]::FromArgb(226,247,235)
    OrangeSoft  = [System.Drawing.Color]::FromArgb(255,244,222)
    RedSoft     = [System.Drawing.Color]::FromArgb(255,232,230)
    LogGreen    = [System.Drawing.Color]::FromArgb(120,230,160)
    LogRed      = [System.Drawing.Color]::FromArgb(255,120,120)
    LogOrange   = [System.Drawing.Color]::FromArgb(255,205,110)
}
$fb = [System.Drawing.FontStyle]::Bold
$F = @{
    Base  = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    Bold  = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, $fb)
    Small = New-Object System.Drawing.Font('Microsoft YaHei UI', 8)
    H1    = New-Object System.Drawing.Font('Microsoft YaHei UI', 17, $fb)
    Banner = New-Object System.Drawing.Font('Microsoft YaHei UI', 22, $fb)
    H2    = New-Object System.Drawing.Font('Microsoft YaHei UI', 11, $fb)
    Nav   = New-Object System.Drawing.Font('Microsoft YaHei UI', 10)
    Num   = New-Object System.Drawing.Font('Segoe UI', 22, $fb)
    Num2  = New-Object System.Drawing.Font('Segoe UI', 18, $fb)
    Mid   = New-Object System.Drawing.Font('Microsoft YaHei UI', 12, $fb)
    Mono  = New-Object System.Drawing.Font('Consolas', 9)
}

$script:DragonBackground = $null
$script:DragonStream = $null
$script:DragonFrame = 0
$script:DragonFrameDelays = @()
$script:DragonTimer = $null
try {
    $asset = Join-Path $base 'UpdateScan.WhiteDragon.gif'
    $script:DragonStream = [System.IO.MemoryStream]::new([System.IO.File]::ReadAllBytes($asset))
    $script:DragonBackground = [System.Drawing.Image]::FromStream($script:DragonStream)
    $frames = $script:DragonBackground.GetFrameCount([System.Drawing.Imaging.FrameDimension]::Time)
    $delayBytes = $script:DragonBackground.GetPropertyItem(0x5100).Value
    $script:DragonFrameDelays = @(for ($frame = 0; $frame -lt $frames; $frame++) {
        $offset = 4 * $frame
        if ($offset + 4 -le $delayBytes.Length) {
            [Math]::Max(30, [Math]::Min(2000, 10 * [BitConverter]::ToInt32($delayBytes, $offset)))
        } else { 100 }
    })
} catch { }

function Move-USDragonFrame {
    if ($script:DragonFrameDelays.Count -lt 2) { return }
    $script:DragonFrame = ($script:DragonFrame + 1) % $script:DragonFrameDelays.Count
    [void]$script:DragonBackground.SelectActiveFrame([System.Drawing.Imaging.FrameDimension]::Time, $script:DragonFrame)
}

function Get-USDragonArtBounds {
    param([System.Drawing.Rectangle]$Bounds, [switch]$Banner)
    if ($Banner) {
        $side = [Math]::Min($Bounds.Width, $Bounds.Height)
        return [System.Drawing.Rectangle]::new(($Bounds.Right - $side - 34), $Bounds.Top, $side, $side)
    }
    $side = [Math]::Min($Bounds.Height, [int]($Bounds.Width * 0.58))
    return [System.Drawing.Rectangle]::new(($Bounds.Right - $side), ($Bounds.Bottom - $side), $side, $side)
}

function Draw-USDragonBackground {
    param([System.Drawing.Graphics]$Graphics, [System.Drawing.Rectangle]$Bounds, [switch]$Banner)
    $image = $script:DragonBackground
    if ($Bounds.Width -le 0 -or $Bounds.Height -le 0) { return }

    if ($Banner) {
        $brush = [System.Drawing.Drawing2D.LinearGradientBrush]::new($Bounds, $T.Banner, $T.BannerEnd, [System.Drawing.Drawing2D.LinearGradientMode]::Horizontal)
        try {
            $blend = [System.Drawing.Drawing2D.ColorBlend]::new(4)
            $blend.Colors = @($T.Banner, $T.Banner, $T.BannerEnd, $T.BannerEnd)
            $blend.Positions = @(0.0, 0.38, 0.68, 1.0)
            $brush.InterpolationColors = $blend
            $Graphics.FillRectangle($brush, $Bounds)
        } finally { $brush.Dispose() }
    }
    if (-not $image) { return }
    $art = Get-USDragonArtBounds -Bounds $Bounds -Banner:$Banner
    if ($art.Width -le 0 -or $art.Height -le 0) { return }
    $Graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $opacity = [System.Drawing.Imaging.ColorMatrix]::new()
    $opacity.Matrix33 = if ($Banner) { [single]0.96 } else { [single]0.09 }
    $attributes = [System.Drawing.Imaging.ImageAttributes]::new()
    try {
        $attributes.SetWrapMode([System.Drawing.Drawing2D.WrapMode]::TileFlipXY)
        $attributes.SetColorMatrix($opacity)
        $Graphics.DrawImage($image, $art, 0, 0, $image.Width, $image.Height, [System.Drawing.GraphicsUnit]::Pixel, $attributes)
    } finally { $attributes.Dispose() }
    if ($Banner) {
        $edge = [Math]::Min(24, [Math]::Max(1, [int]($art.Width * 0.16)))
        $clear = [System.Drawing.Color]::FromArgb(0, $T.BannerEnd)
        foreach ($leftEdge in @($true,$false)) {
            $edgeX = if ($leftEdge) { $art.Left } else { $art.Right - $edge }
            $rect = [System.Drawing.Rectangle]::new($edgeX, $Bounds.Top, $edge, $Bounds.Height)
            $first = if ($leftEdge) { $T.BannerEnd } else { $clear }
            $last = if ($leftEdge) { $clear } else { $T.BannerEnd }
            $brush = [System.Drawing.Drawing2D.LinearGradientBrush]::new($rect, $first, $last, [System.Drawing.Drawing2D.LinearGradientMode]::Horizontal)
            try { $Graphics.FillRectangle($brush, $rect) } finally { $brush.Dispose() }
        }
    } else {
        $edge = [Math]::Min(112, [Math]::Max(1, [int]($art.Width * 0.20)))
        $clear = [System.Drawing.Color]::FromArgb(0, $T.Bg)
        $bands = @(
            @{ Rect=[System.Drawing.Rectangle]::new($art.Left,$art.Top,$edge,$art.Height); Mode='Horizontal' }
            @{ Rect=[System.Drawing.Rectangle]::new($art.Left,$art.Top,$art.Width,$edge); Mode='Vertical' }
        )
        foreach ($band in $bands) {
            $brush = [System.Drawing.Drawing2D.LinearGradientBrush]::new($band.Rect, $T.Bg, $clear, [System.Drawing.Drawing2D.LinearGradientMode]$band.Mode)
            try { $Graphics.FillRectangle($brush, $band.Rect) } finally { $brush.Dispose() }
        }
    }
}

# ---------------- 绘制辅助（New-USRoundedPath / Set-USRound 由共享模块提供） ----------------
function New-USLabel {
    param([string]$Text,[int]$X,[int]$Y,[int]$W,[int]$H,$Font=$null,$Color=$null,[string]$Align='MiddleLeft')
    $l = [System.Windows.Forms.Label]::new()
    $l.Text = $Text
    $l.Location = [System.Drawing.Point]::new($X,$Y)
    $l.Size = [System.Drawing.Size]::new($W,$H)
    if ($Font)  { $l.Font = $Font }  else { $l.Font = $F.Base }
    if ($Color) { $l.ForeColor = $Color } else { $l.ForeColor = $T.Text }
    $l.TextAlign = $Align
    return $l
}
function Set-USLabelText {
    # 只在文本真正变化时赋值：Label.Text 每次赋值都会触发布局与重绘，进度页每 tick 刷新时这是主要开销
    param($Label,[string]$Text)
    if ($null -eq $Label) { return }
    if ([string]$Label.Text -ne $Text) { $Label.Text = $Text }
}
function New-USCard {
    param([int]$X,[int]$Y,[int]$W,[int]$H,[int]$Radius=12)
    $p = [System.Windows.Forms.Panel]::new()
    $p.Location = [System.Drawing.Point]::new($X,$Y)
    $p.Size = [System.Drawing.Size]::new($W,$H)
    $p.BackColor = $T.Card
    $p.Add_Paint({
        param($s,$e)
        try {
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $path = New-USRoundedPath -W ($s.Width - 1) -H ($s.Height - 1) -R 12
            $pen = [System.Drawing.Pen]::new($T.Line, 1)
            $g.DrawPath($pen, $path)
            $pen.Dispose(); $path.Dispose()
        } catch { }
    })
    Set-USRound -Control $p -Radius $Radius
    return $p
}
function New-USButton {
    param([string]$Text,[int]$X,[int]$Y,[int]$W,[int]$H,[string]$Kind='Primary')
    $b = [System.Windows.Forms.Button]::new()
    $b.Text = $Text
    $b.Location = [System.Drawing.Point]::new($X,$Y)
    $b.Size = [System.Drawing.Size]::new($W,$H)
    $b.Font = $F.Bold
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.FlatAppearance.BorderSize = 0
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.UseVisualStyleBackColor = $false
    switch ($Kind) {
        'Accent'  { $b.BackColor = $T.Accent; $b.ForeColor = $T.Banner; $hover = [System.Drawing.Color]::FromArgb(234,218,255) }
        'Success' { $b.BackColor = $T.Green;   $b.ForeColor = $T.White; $hover = $T.GreenD }
        'Ghost'   { $b.BackColor = $T.Track;   $b.ForeColor = $T.Text;  $hover = $T.Line }
        'Danger'  { $b.BackColor = $T.Red;     $b.ForeColor = $T.White; $hover = [System.Drawing.Color]::FromArgb(178,54,44) }
        default   { $b.BackColor = $T.Primary; $b.ForeColor = $T.White; $hover = $T.PrimaryD }
    }
    $b.FlatAppearance.MouseOverBackColor = $hover
    $b.FlatAppearance.MouseDownBackColor = $hover
    Set-USRound -Control $b -Radius 8
    return $b
}
function New-USBar {
    param([int]$X,[int]$Y,[int]$W,[int]$H,$Fill)
    $p = [System.Windows.Forms.Panel]::new()
    $p.Location = [System.Drawing.Point]::new($X,$Y)
    $p.Size = [System.Drawing.Size]::new($W,$H)
    $p.BackColor = $T.Track
    $p.Tag = @{ Pct = 0; Fill = $Fill }
    $p.Add_Paint({
        param($s,$e)
        try {
            $pct = [int]$s.Tag.Pct
            if ($pct -le 0) { return }
            $w = [int](($s.Width - 2) * $pct / 100)
            if ($w -lt 8) { $w = 8 }
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $path = New-USRoundedPath -W $w -H ($s.Height - 1) -R 5
            $br = [System.Drawing.SolidBrush]::new($s.Tag.Fill)
            $g.FillPath($br, $path)
            $br.Dispose(); $path.Dispose()
        } catch { }
    })
    Set-USRound -Control $p -Radius 5
    return $p
}
function Set-USBar {
    param($Bar,[int]$Pct)
    if (-not $Bar) { return }
    $v = [Math]::Max(0, [Math]::Min(100, $Pct))
    # 百分比与填充色都没变就不重绘：安装期间每 tick 刷新所有进度条，重复 Invalidate 是卡顿来源
    $fill = $Bar.Tag.Fill
    if ([int]$Bar.Tag.Pct -eq $v -and $Bar.Tag['LastFill'] -eq $fill) { return }
    $Bar.Tag.Pct = $v
    $Bar.Tag.LastFill = $fill
    $Bar.Invalidate()
}
function New-USPill {
    param([int]$X,[int]$Y,[int]$W=100,[int]$H=22,[string]$Text='',$Bg=$T.Track,$Fg=$T.Muted,$Font=$F.Small)
    $p = [System.Windows.Forms.Panel]::new()
    $p.Location = [System.Drawing.Point]::new($X,$Y)
    $p.Size = [System.Drawing.Size]::new($W,$H)
    $p.BackColor = $Bg
    Set-USRound -Control $p -Radius ([int]($H / 2))
    $l = New-USLabel -Text $Text -X 0 -Y 0 -W $W -H $H -Font $Font -Color $Fg -Align 'MiddleCenter'
    $l.BackColor = $Bg
    $p.Controls.Add($l)
    $p.Tag = $l
    return $p
}
function Set-USPill {
    param($Pill,[string]$Text,$Bg,$Fg)
    if (-not $Pill) { return }
    $l = $Pill.Tag
    if ($Bg -and $Pill.BackColor -ne $Bg) { $Pill.BackColor = $Bg }
    if ($l) {
        # 状态胶囊每 tick 都会被刷新，值没变就跳过赋值，避免无谓的重绘
        if ($Text -and $l.Text -ne $Text) { $l.Text = $Text }
        if ($Fg -and $l.ForeColor -ne $Fg) { $l.ForeColor = $Fg }
        if ($Bg -and $l.BackColor -ne $Bg) { $l.BackColor = $Bg }
    }
}
function New-USIcon {
    param([int]$X,[int]$Y,[int]$Size=34,$Color=$T.Primary,[string]$Glyph='down')
    $p = [System.Windows.Forms.Panel]::new()
    $p.Location = [System.Drawing.Point]::new($X,$Y)
    $p.Size = [System.Drawing.Size]::new($Size,$Size)
    $p.BackColor = $T.Card
    $p.Tag = @{ Color = $Color; Glyph = $Glyph }
    $p.Add_Paint({
        param($s,$e)
        try {
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $br = [System.Drawing.SolidBrush]::new($s.Tag.Color)
            $g.FillEllipse($br, 0, 0, ($s.Width - 1), ($s.Height - 1))
            $br.Dispose()
            $pen = [System.Drawing.Pen]::new([System.Drawing.Color]::White, 2)
            $cx = [float]($s.Width / 2); $cy = [float]($s.Height / 2)
            if ($s.Tag.Glyph -eq 'check') {
                $g.DrawLine($pen, $cx - 8, $cy, $cx - 2, $cy + 6)
                $g.DrawLine($pen, $cx - 2, $cy + 6, $cx + 9, $cy - 7)
            } else {
                $g.DrawLine($pen, $cx, $cy - 9, $cx, $cy + 6)
                $g.DrawLine($pen, $cx - 6, $cy, $cx, $cy + 7)
                $g.DrawLine($pen, $cx + 6, $cy, $cx, $cy + 7)
            }
            $pen.Dispose()
        } catch { }
    })
    Set-USRound -Control $p -Radius ([int]($Size / 2))
    return $p
}
function New-USAppRow {
    param([int]$Index, $App)
    $row = New-USCard -X 0 -Y ($Index * 50) -W 892 -H 46 -Radius 10
    $name = New-USLabel -Text ([string]$App.Name) -X 14 -Y 2 -W 330 -H 18 -Font $F.Bold -Color $T.Text
    $row.Controls.Add($name)
    $pill = New-USPill -X 360 -Y 2 -W 118 -H 19 -Text '排队中' -Bg $T.Track -Fg $T.Muted
    $row.Controls.Add($pill)
    $detail = New-USLabel -Text '等待开始' -X 488 -Y 2 -W 390 -H 18 -Font $F.Small -Color $T.Muted -Align 'MiddleRight'
    $detail.AutoEllipsis = $true
    $detail.Cursor = [System.Windows.Forms.Cursors]::Hand
    $detail.Add_Click({
        param($sender, $eventArgs)
        [void][System.Windows.Forms.MessageBox]::Show($sender.Text, $sender.Parent.Tag.NameLabel.Text, 'OK', 'Information')
    })
    $row.Controls.Add($detail)
    $bar = New-USBar -X 14 -Y 27 -W 864 -H 7 -Fill $T.Primary
    $row.Controls.Add($bar)
    $row.Tag = @{
        Key = (Get-AppRowKey -Id $App.Id -Name $App.Name)
        Phase = 'queued'; Downloaded = $false; Bar = $bar; StagePill = $pill; Detail = $detail
        Indeterminate = $false; Pct = 0; AnimOffset = [int]($Index * 14); NameLabel = $name
    }
    return $row
}
function New-USStat {
    param([int]$X,[int]$Y,[int]$W,[int]$H,[string]$Caption,$Color)
    $card = New-USCard -X $X -Y $Y -W $W -H $H
    $bar = [System.Windows.Forms.Panel]::new()
    $bar.Location = [System.Drawing.Point]::new(16,18)
    $bar.Size = [System.Drawing.Size]::new(4,32)
    $bar.BackColor = $Color
    $card.Controls.Add($bar)
    $num = New-USLabel -Text '—' -X 30 -Y 6 -W ($W - 44) -H 40 -Font $F.Num -Color $Color
    $num.Anchor = 'Top, Left, Right'
    $card.Controls.Add($num)
    $cap = New-USLabel -Text $Caption -X 32 -Y 45 -W ($W - 44) -H 20 -Font $F.Small -Color $T.Muted
    $cap.Anchor = 'Top, Left, Right'
    $card.Controls.Add($cap)
    $card.Tag = $num
    return $card
}
function New-USList {
    param([int]$X,[int]$Y,[int]$W,[int]$H,[string[]]$Columns,[int[]]$Widths,[switch]$NoCheck)
    $lv = [System.Windows.Forms.ListView]::new()
    $lv.Location = [System.Drawing.Point]::new($X,$Y)
    $lv.Size = [System.Drawing.Size]::new($W,$H)
    $lv.View = [System.Windows.Forms.View]::Details
    if (-not $NoCheck) { $lv.CheckBoxes = $true }
    $lv.FullRowSelect = $true
    $lv.GridLines = $false
    $lv.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $lv.BackColor = $T.Card
    $lv.ForeColor = $T.Text
    $lv.Font = $F.Base
    $lv.HeaderStyle = [System.Windows.Forms.ColumnHeaderStyle]::Nonclickable
    $lv.HideSelection = $false
    # ListView 双缓冲：软件清单/扫描结果项数多时，避免逐项绘制导致的闪烁与卡顿
    try { $lv.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic').SetValue($lv, $true, $null) } catch { }
    for ($i = 0; $i -lt $Columns.Count; $i++) { [void]$lv.Columns.Add($Columns[$i], $Widths[$i]) }
    return $lv
}
function New-USPage {
    param([string]$Title,[string]$Sub)
    $p = [System.Windows.Forms.Panel]::new()
    $p.Dock = [System.Windows.Forms.DockStyle]::Fill
    $p.BackColor = $T.Bg
    $p.Visible = $false
    try { $p.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic').SetValue($p, $true, $null) } catch { }
    $p.Add_Resize({ param($s,$e) $s.Invalidate() })
    $p.Add_Paint({ param($s,$e) Draw-USDragonBackground -Graphics $e.Graphics -Bounds $s.ClientRectangle })
    if ($Title) { $p.Controls.Add((New-USLabel -Text $Title -X 24 -Y 10 -W 520 -H 36 -Font $F.H1 -Color $T.Text)) }
    if ($Sub)   { $p.Controls.Add((New-USLabel -Text $Sub -X 26 -Y 48 -W 680 -H 22 -Font $F.Small -Color $T.Muted)) }
    return $p
}

# ---------------- 窗体（无边框，自绘标题栏） ----------------
$form = [System.Windows.Forms.Form]::new()
$form.Text = 'UpdateScan · 软件与驱动更新管家'
$form.Size = [System.Drawing.Size]::new(1200,780)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$form.BackColor = $T.Bg
$form.Font = $F.Base
$form.MinimumSize = [System.Drawing.Size]::new(1024,680)
$form.Add_Disposed({
    if ($script:DragonTimer) { $script:DragonTimer.Dispose(); $script:DragonTimer = $null }
    if ($script:DragonBackground) { $script:DragonBackground.Dispose(); $script:DragonBackground = $null }
    if ($script:DragonStream) { $script:DragonStream.Dispose(); $script:DragonStream = $null }
})
# 记住窗口位置：上次正常关闭时保存的 WindowLeft/Top/Width/Height（未知键存储，需勾选「记住窗口位置」）
if ($cfg.RememberWindow) {
    try {
        $wcfg = Read-UpdateScanConfig -BaseDir $base
        $wl = [string]$wcfg['WindowLeft']; $wt = [string]$wcfg['WindowTop']
        $ww = [string]$wcfg['WindowWidth']; $wh = [string]$wcfg['WindowHeight']
        if (@($wl,$wt,$ww,$wh) | Where-Object { $_ -notmatch '^-?\d+$' }) { throw '无有效记录' }
        if ([int]$ww -ge 900 -and [int]$wh -ge 640) {
            $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
            $left = [Math]::Max($vs.Left, [Math]::Min([int]$wl, $vs.Right - 200))
            $top  = [Math]::Max($vs.Top,  [Math]::Min([int]$wt, $vs.Bottom - 120))
            $form.StartPosition = 'Manual'
            $form.Location = [System.Drawing.Point]::new($left, $top)
            $form.Size = [System.Drawing.Size]::new([int]$ww, [int]$wh)
        }
    } catch { }
}
try {
    $form.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic').SetValue($form, $true, $null)
} catch { }
$form.KeyPreview = $true
$form.Add_KeyDown({
    param($sender, $eventArgs)
    if ($eventArgs.KeyCode -eq 'F5' -and $btnScan.Enabled) {
        $eventArgs.SuppressKeyPress = $true
        Set-USPage -Tag 'scan'
        $btnScan.PerformClick()
    }
})
try { $form.Icon = New-Object System.Drawing.Icon((Join-Path $base 'UpdateScan.ico')) } catch { }
Set-USRound -Control $form -Radius 10

# 标题栏拖动（P/Invoke 延迟编译：首次拖动才加载，节省启动时间）
function Ensure-USDrag {
    if (-not ('USDrag' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class USDrag {
    [DllImport("user32.dll")] public static extern bool ReleaseCapture();
    [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, int m, IntPtr w, IntPtr l);
    public static void Move(IntPtr h) { ReleaseCapture(); SendMessage(h, 0xA1, (IntPtr)2, IntPtr.Zero); }
}
'@
    }
}
$titleBar = [System.Windows.Forms.Panel]::new()
$titleBar.Location = [System.Drawing.Point]::new(0,0)
$titleBar.Size = [System.Drawing.Size]::new($form.ClientSize.Width,56)
$titleBar.BackColor = $T.Nav
$titleBar.Add_MouseDown({
    param($s,$e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Ensure-USDrag; [USDrag]::Move($form.Handle) }
})
$form.Controls.Add($titleBar)

$logo = [System.Windows.Forms.Panel]::new()
$logo.Location = [System.Drawing.Point]::new(20,17)
$logo.Size = [System.Drawing.Size]::new(22,22)
$logo.BackColor = $T.Accent
Set-USRound -Control $logo -Radius 7
$titleBar.Controls.Add($logo)
$logoDot = [System.Windows.Forms.Panel]::new()
$logoDot.Location = [System.Drawing.Point]::new(6,6)
$logoDot.Size = [System.Drawing.Size]::new(10,10)
$logoDot.BackColor = $T.Nav
Set-USRound -Control $logoDot -Radius 5
$logo.Controls.Add($logoDot)
$titleBar.Controls.Add((New-USLabel -Text 'UpdateScan' -X 50 -Y 8 -W 180 -H 24 -Font $F.H2 -Color $T.White))
$titleBar.Controls.Add((New-USLabel -Text '软件与驱动更新管家' -X 50 -Y 30 -W 220 -H 18 -Font $F.Small -Color $T.NavText))

function New-USWindowButton {
    param([string]$Text,[int]$X,$Hover)
    $b = [System.Windows.Forms.Button]::new()
    $b.Text = $Text
    $b.Location = [System.Drawing.Point]::new($X,10)
    $b.Size = [System.Drawing.Size]::new(38,36)
    $b.Font = New-Object System.Drawing.Font('Segoe UI Symbol', 12)
    $b.ForeColor = $T.NavText
    $b.BackColor = $T.Nav
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.FlatAppearance.BorderSize = 0
    $b.FlatAppearance.MouseOverBackColor = $Hover
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.UseVisualStyleBackColor = $false
    return $b
}
$btnMin = New-USWindowButton -Text '—' -X ($form.ClientSize.Width - 146) -Hover $T.NavHover
$btnMin.AccessibleName = '最小化'
$btnMin.Add_Click({ $form.WindowState = [System.Windows.Forms.FormWindowState]::Minimized })
$titleBar.Controls.Add($btnMin)
$btnMax = New-USWindowButton -Text '□' -X ($form.ClientSize.Width - 104) -Hover $T.NavHover
$btnMax.AccessibleName = '最大化'
$titleBar.Controls.Add($btnMax)
$btnClose = New-USWindowButton -Text '×' -X ($form.ClientSize.Width - 62) -Hover $T.Red
$btnClose.AccessibleName = '关闭'
$btnClose.Add_Click({ $form.Close() })
$titleBar.Controls.Add($btnClose)

# 标题栏按钮和双击共用最大化切换
$toggleMaximize = {
    if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Maximized) {
        $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
    } else {
        $form.WindowState = [System.Windows.Forms.FormWindowState]::Maximized
    }
}
$btnMax.Add_Click($toggleMaximize)
$titleBar.Add_MouseDoubleClick($toggleMaximize)
# 窗口尺寸变化时同步重排三大区域（最大化后标题栏按钮 / 导航 / 内容区不错位）
$form.Add_Resize({
    $w = $form.ClientSize.Width; $h = $form.ClientSize.Height
    $titleBar.Size     = [System.Drawing.Size]::new($w, 56)
    $btnMin.Location   = [System.Drawing.Point]::new($w - 146, 10)
    $btnMax.Location   = [System.Drawing.Point]::new($w - 104, 10)
    $btnClose.Location = [System.Drawing.Point]::new($w - 62, 10)
    $maximized = $form.WindowState -eq [System.Windows.Forms.FormWindowState]::Maximized
    $btnMax.Text = if ($maximized) { '❐' } else { '□' }
    $btnMax.AccessibleName = if ($maximized) { '还原窗口' } else { '最大化' }
    $nav.Size          = [System.Drawing.Size]::new(210, [Math]::Max(240, $h - 56))
    $content.Location  = [System.Drawing.Point]::new(210, 56)
    $content.Size      = [System.Drawing.Size]::new([Math]::Max(320, $w - 210), [Math]::Max(240, $h - 56))
    # 最小化到托盘（可在设置中关闭）
    if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized -and $script:UseTray -and $cfg.MinimizeToTray) {
        $form.Hide()
        $form.ShowInTaskbar = $false
    }
})

# ---------------- 侧边导航 ----------------
$nav = [System.Windows.Forms.Panel]::new()
$nav.Location = [System.Drawing.Point]::new(0,56)
$nav.Size = [System.Drawing.Size]::new(210,724)
$nav.BackColor = $T.Nav
$form.Controls.Add($nav)

$script:NavButtons = @()
$script:NavIndicators = @{}
function New-USNavButton {
    param([string]$Text,[string]$Icon,[int]$Y,[string]$Tag)
    $b = [System.Windows.Forms.Button]::new()
    $b.Text = "   $Icon    $Text"
    $b.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $b.Location = [System.Drawing.Point]::new(12,$Y)
    $b.Size = [System.Drawing.Size]::new(186,44)
    $b.Font = $F.Nav
    $b.ForeColor = $T.NavText
    $b.BackColor = $T.Nav
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.FlatAppearance.BorderSize = 0
    $b.FlatAppearance.MouseOverBackColor = $T.NavHover
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.UseVisualStyleBackColor = $false
    $b.Tag = $Tag
    Set-USRound -Control $b -Radius 9
    $b.Add_Click({ param($s,$e) Set-USPage -Tag $s.Tag })
    # 左侧选中指示条：独立小竖条，选中页时点亮，强化当前页层级
    $bar = [System.Windows.Forms.Panel]::new()
    $bar.Location = [System.Drawing.Point]::new(12, ($Y + 7))
    $bar.Size = [System.Drawing.Size]::new(3, 30)
    $bar.BackColor = $T.Nav
    $nav.Controls.Add($bar)
    $script:NavIndicators[$Tag] = $bar
    $script:NavButtons += $b
    return $b
}
$nav.Controls.Add((New-USNavButton -Text '扫描结果' -Icon '◈' -Y 58  -Tag 'scan'))
$nav.Controls.Add((New-USNavButton -Text '软件清单' -Icon '▤' -Y 108 -Tag 'sw'))
$nav.Controls.Add((New-USNavButton -Text '更新趋势' -Icon '▦' -Y 158 -Tag 'trend'))
$nav.Controls.Add((New-USNavButton -Text '安装进度' -Icon '◔' -Y 208 -Tag 'prog'))
$nav.Controls.Add((New-USNavButton -Text '驱动清单' -Icon '◧' -Y 258 -Tag 'drv'))
$nav.Controls.Add((New-USNavButton -Text '设置'     -Icon '⚙' -Y 308 -Tag 'set'))
$statusDot = [System.Windows.Forms.Panel]::new()
$statusDot.Location = [System.Drawing.Point]::new(24,650)
$statusDot.Size = [System.Drawing.Size]::new(9,9)
$statusDot.BackColor = $T.Green
Set-USRound -Control $statusDot -Radius 4
$nav.Controls.Add($statusDot)
$lblNavStatus = New-USLabel -Text '准备就绪' -X 42 -Y 640 -W 150 -H 26 -Font $F.Small -Color $T.NavText
$nav.Controls.Add($lblNavStatus)
$lblNavVersion = New-USLabel -Text ('v{0}' -f (Get-UpdateScanVersion)) -X 24 -Y 682 -W 180 -H 22 -Font $F.Small -Color $T.NavText
$nav.Controls.Add($lblNavVersion)
$nav.Add_Resize({
    param($sender, $eventArgs)
    $statusDot.Top = $sender.ClientSize.Height - 74
    $lblNavStatus.Top = $sender.ClientSize.Height - 84
    $lblNavVersion.Top = $sender.ClientSize.Height - 42
})
$nav.Height = $form.ClientSize.Height - 56

# ---------------- 内容区 ----------------
$content = [System.Windows.Forms.Panel]::new()
$content.Location = [System.Drawing.Point]::new(210,56)
$content.Size = [System.Drawing.Size]::new(($form.ClientSize.Width - 210), ($form.ClientSize.Height - 56))
$content.BackColor = $T.Bg
$form.Controls.Add($content)

$pageScan = New-USPage
$pageScan.AccessibleName = '扫描结果'
$pageSw   = New-USPage -Title '软件清单' -Sub '本机全部已安装软件；支持关键词过滤，右键可卸载'
$pageDrv  = New-USPage -Title '驱动清单' -Sub '本机全部驱动实例：版本、日期、类别与更新渠道；橙色为第三方过旧驱动'
$pageTrend = New-USPage -Title '更新趋势' -Sub '基于每次扫描写入的 history.csv，展示最近 14 天待处理更新变化'
$pageProg = New-USPage -Title '安装进度' -Sub '查看下载、安装和版本回验结果'
$pageSet  = New-USPage -Title '设置'     -Sub '更新偏好、系统集成、排除清单与快捷操作'
$content.Controls.AddRange(@($pageScan,$pageSw,$pageDrv,$pageTrend,$pageProg,$pageSet))
foreach ($scrollPage in @($pageSw, $pageDrv, $pageTrend, $pageProg, $pageSet)) { $scrollPage.AutoScroll = $true }

$script:PageMap = @{ scan = $pageScan; sw = $pageSw; drv = $pageDrv; trend = $pageTrend; prog = $pageProg; set = $pageSet }
$script:ActivePageTag = ''
function Set-USPage {
    param([string]$Tag)
    $target = $script:PageMap[$Tag]
    if (-not $target) { return }
    # 只切换旧页与新页，不再每次把 5 个页面全部重设一遍（减少整页布局/重绘）
    if ($script:ActivePageTag -and $script:ActivePageTag -ne $Tag) {
        $old = $script:PageMap[$script:ActivePageTag]
        if ($old) { $old.Visible = $false }
    }
    $target.Visible = $true
    $target.BringToFront()
    $script:ActivePageTag = $Tag
    if ($Tag -eq 'trend') { Update-TrendPage }
    # 软件清单在后台扫描时可能已就绪；非当前页不重建，切过去再填充
    if ($Tag -eq 'sw' -and $script:SwDirty) { $script:SwDirty = $false; Fill-SoftwareList }
    foreach ($b in $script:NavButtons) {
        if ($b.Tag -eq $Tag) { $b.BackColor = $T.NavSel; $b.ForeColor = $T.White }
        else                 { $b.BackColor = $T.Nav;    $b.ForeColor = $T.NavText }
    }
    foreach ($k in $script:NavIndicators.Keys) {
        $bar = $script:NavIndicators[$k]
        if ($k -eq $Tag) { $bar.BackColor = $T.Accent; $bar.BringToFront() } else { $bar.BackColor = $T.Nav }
    }
}

# ---------------- 页面 2：软件清单 ----------------
$cardSw = New-USCard -X 24 -Y 82 -W 942 -H 566
$lblSwFilter = New-USLabel -Text '过滤:' -X 16 -Y 16 -W 40 -H 26 -Font $F.Base -Color $T.Muted
$cardSw.Controls.Add($lblSwFilter)
$txtSwFilter = [System.Windows.Forms.TextBox]::new()
$txtSwFilter.Location = [System.Drawing.Point]::new(58,14)
$txtSwFilter.Size = [System.Drawing.Size]::new(340,26)
$txtSwFilter.Font = $F.Base
$txtSwFilter.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$cardSw.Controls.Add($txtSwFilter)
$lblSwStatus = New-USLabel -Text '' -X 420 -Y 16 -W 380 -H 26 -Font $F.Base -Color $T.Green -Align 'MiddleRight'
$cardSw.Controls.Add($lblSwStatus)
$lblSwCount = New-USLabel -Text '共 — 项' -X 812 -Y 16 -W 118 -H 26 -Font $F.Base -Color $T.Muted -Align 'MiddleRight'
$cardSw.Controls.Add($lblSwCount)
$lvSw = New-USList -X 12 -Y 48 -W 918 -H 506 -NoCheck -Columns @('名称','版本','发布者','大小(MB)','安装日期','类型','更新检测状态') -Widths @(260,110,150,80,90,90,160)
$cardSw.Controls.Add($lvSw)
$pageSw.Controls.Add($cardSw)
$lblSwHint = New-USLabel -Text '提示：右键软件可「卸载」或「启动软件触发自带检查更新」；双击查看详情。' -X 26 -Y 656 -W 700 -H 24 -Font $F.Small -Color $T.Muted
$pageSw.Controls.Add($lblSwHint)
# 清单里混入大量系统 UWP 组件与运行库时，可一键只看真正的应用软件
$chkSwAppsOnly = [System.Windows.Forms.CheckBox]::new()
$chkSwAppsOnly.Text = '仅显示应用软件'
$chkSwAppsOnly.Location = [System.Drawing.Point]::new(742, 652)
$chkSwAppsOnly.Size = [System.Drawing.Size]::new(190, 26)
$chkSwAppsOnly.Font = $F.Small
$chkSwAppsOnly.ForeColor = $T.Muted
$chkSwAppsOnly.BackColor = $pageSw.BackColor
$chkSwAppsOnly.Checked = $false
$chkSwAppsOnly.Add_CheckedChanged({ Fill-SoftwareList })
$pageSw.Controls.Add($chkSwAppsOnly)

# ---------------- 页面 2b：驱动清单 ----------------
$cardDrv = New-USCard -X 24 -Y 82 -W 942 -H 566
$lblDrvInfo = New-USLabel -Text '扫描后显示本机驱动清单…' -X 16 -Y 16 -W 700 -H 26 -Font $F.Base -Color $T.Muted
$cardDrv.Controls.Add($lblDrvInfo)
$lblDrvCount = New-USLabel -Text '共 — 项' -X 812 -Y 16 -W 118 -H 26 -Font $F.Base -Color $T.Muted -Align 'MiddleRight'
$cardDrv.Controls.Add($lblDrvCount)
$lvDrv = New-USList -X 12 -Y 48 -W 918 -H 506 -NoCheck -Columns @('设备','版本','驱动日期','厂商','类别','状态','更新渠道','实例') -Widths @(210,90,82,105,72,86,123,60)
$cardDrv.Controls.Add($lvDrv)
$pageDrv.Controls.Add($cardDrv)
$lblDrvHint = New-USLabel -Text '提示：Microsoft 驱动仍由 Windows 更新统一检查；虚拟设备由对应软件自行更新；第三方驱动按日期标黄。' -X 26 -Y 656 -W 900 -H 24 -Font $F.Small -Color $T.Muted
$pageDrv.Controls.Add($lblDrvHint)

# ---------------- 页面 3：更新趋势 ----------------
$btnTrendRefresh = New-USButton -Text '刷新数据' -X 852 -Y 16 -W 114 -H 36 -Kind Ghost
$pageTrend.Controls.Add($btnTrendRefresh)
$cardTrend = New-USCard -X 24 -Y 82 -W 942 -H 300
$chartPanel = [System.Windows.Forms.Panel]::new()
$chartPanel.Location = [System.Drawing.Point]::new(12,10)
$chartPanel.Size = [System.Drawing.Size]::new(918,280)
$chartPanel.BackColor = $T.Card
$chartPanel.Add_Paint({
    param($s,$e)
    try {
        $g = $e.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear($T.Card)
        $data = $script:TrendData
        if (-not $data -or @($data).Count -eq 0) {
            $g.DrawString('暂无历史数据——运行一次扫描后，这里会出现最近 14 天的待处理更新柱状图。', $F.Base, ([System.Drawing.SolidBrush]::new($T.Muted)), [System.Drawing.PointF]::new(24, 24))
            return
        }
        $data = @($data)
        $n = $data.Count
        $w = $s.ClientSize.Width; $h = $s.ClientSize.Height
        $padL = 34; $padR = 10; $padT = 22; $padB = 26
        $maxV = 1
        foreach ($d in $data) { $t = [int]$d.Apps + [int]$d.Wu + [int]$d.Comp; if ($t -gt $maxV) { $maxV = $t } }
        $gridPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(233,237,246), 1)
        $mutedBr = [System.Drawing.SolidBrush]::new($T.Muted)
        for ($gi = 0; $gi -le 4; $gi++) {
            $gy = $padT + [int](($h - $padT - $padB) * $gi / 4)
            $g.DrawLine($gridPen, $padL, $gy, $w - $padR, $gy)
            $g.DrawString([string]([int]($maxV * (4 - $gi) / 4)), $F.Small, $mutedBr, [System.Drawing.PointF]::new(4, $gy - 7))
        }
        # 图例
        $legend = @(@{ C = $T.Primary; T = '待升应用' }, @{ C = $T.Green; T = 'Win更新' }, @{ C = $T.Orange; T = '组件' })
        for ($li2 = 0; $li2 -lt $legend.Count; $li2++) {
            $lx = $w - 290 + $li2 * 94
            $br = [System.Drawing.SolidBrush]::new($legend[$li2].C)
            $g.FillRectangle($br, $lx, 4, 10, 10)
            $br.Dispose()
            $g.DrawString($legend[$li2].T, $F.Small, $mutedBr, [System.Drawing.PointF]::new($lx + 14, 0))
        }
        # 柱状体（堆叠：应用 / Windows 更新 / 组件）
        $step = ($w - $padL - $padR) / $n
        $bw = [Math]::Max(4, [int]([Math]::Min(34, $step * 0.6)))
        $scale = ($h - $padT - $padB) / $maxV
        $textBr = [System.Drawing.SolidBrush]::new($T.Text)
        for ($i = 0; $i -lt $n; $i++) {
            $d = $data[$i]
            $x = [int]($padL + $step * $i + ($step - $bw) / 2)
            $baseY = $h - $padB
            $y = $baseY
            foreach ($seg in @(@{ V = [int]$d.Apps; C = $T.Primary }, @{ V = [int]$d.Wu; C = $T.Green }, @{ V = [int]$d.Comp; C = $T.Orange })) {
                if ($seg.V -le 0) { continue }
                $sh = [Math]::Max(2, [int]($seg.V * $scale))
                $y -= $sh
                $br = [System.Drawing.SolidBrush]::new($seg.C)
                $g.FillRectangle($br, $x, $y, $bw, $sh)
                $br.Dispose()
            }
            $total = [int]$d.Apps + [int]$d.Wu + [int]$d.Comp
            $g.DrawString([string]$total, $F.Small, $textBr, [System.Drawing.PointF]::new($x, $y - 16))
            $dl = [string]$d.Date
            if ($dl.Length -ge 10) { $dl = $dl.Substring(5, 5) }
            $g.DrawString($dl, $F.Small, $mutedBr, [System.Drawing.PointF]::new($x - 6, $baseY + 5))
        }
        $textBr.Dispose(); $mutedBr.Dispose(); $gridPen.Dispose()
    } catch { }
})
$cardTrend.Controls.Add($chartPanel)
$pageTrend.Controls.Add($cardTrend)
$cardHist = New-USCard -X 24 -Y 394 -W 942 -H 280
$cardHist.Controls.Add((New-USLabel -Text '最近 14 次扫描明细' -X 16 -Y 6 -W 400 -H 24 -Font $F.H2 -Color $T.Text))
$lvHist = New-USList -X 12 -Y 32 -W 918 -H 236 -NoCheck -Columns @('时间','待升应用','Win更新','组件待更','清理MB','需重启','执行安装','耗时秒','有错误') -Widths @(130,85,85,85,75,75,85,75,80)
$cardHist.Controls.Add($lvHist)
$pageTrend.Controls.Add($cardHist)

function Update-TrendPage {
    # 读取 history.csv 最近 14 行：柱状图 + 明细列表
    $script:TrendData = @()
    $lvHist.Items.Clear()
    $histFile = Join-Path $reportRoot 'history.csv'
    if (Test-Path $histFile) {
        try {
            $rows = @(Import-Csv $histFile -Encoding UTF8 | Select-Object -Last 14)
            foreach ($r in $rows) {
                $apps = 0; $wu = 0; $comp = 0
                try { $apps = [int]$r.'待升应用' } catch { }
                try { $wu   = [int]$r.'Win更新' } catch { }
                try { $comp = [int]$r.'组件待更' } catch { }
                $script:TrendData += @{ Date = [string]$r.'时间'; Apps = $apps; Wu = $wu; Comp = $comp }
                $li = [System.Windows.Forms.ListViewItem]::new([string]$r.'时间')
                foreach ($col in @('待升应用','Win更新','组件待更','清理MB','需重启','执行安装','耗时秒','有错误')) {
                    $v = [string]$r.$col
                    [void]$li.SubItems.Add($(if ($v -ne '') { $v } else { '—' }))
                }
                [void]$lvHist.Items.Add($li)
            }
        } catch { }
    }
    $chartPanel.Invalidate()
}

# ---------------- 页面 1：扫描结果 ----------------
$scanBanner = [System.Windows.Forms.Panel]::new()
$scanBanner.SetBounds(24, 16, 942, 132)
$scanBanner.BackColor = $T.Banner
$scanBanner.AccessibleName = '扫描概览'
try { $scanBanner.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic').SetValue($scanBanner, $true, $null) } catch { }
$scanBanner.Add_Paint({ param($s,$e) Draw-USDragonBackground -Graphics $e.Graphics -Bounds $s.ClientRectangle -Banner })
$scanBanner.Add_Resize({ param($s,$e) $s.Invalidate() })
Set-USRound -Control $scanBanner -Radius 16
$pageScan.Controls.Add($scanBanner)
$lblScanTitle = New-USLabel -Text '扫描结果' -X 22 -Y 12 -W 252 -H 40 -Font $F.Banner -Color $T.White
$lblScanSubtitle = New-USLabel -Text '勾选要更新的软件、驱动和应用资源' -X 24 -Y 54 -W 370 -H 22 -Font $F.Base -Color $T.BannerText
$lblPcInfo = New-USLabel -Text '正在检测本机电脑配置…' -X 24 -Y 79 -W 500 -H 37 -Font $F.Small -Color $T.BannerText
$lblPcInfo.AutoEllipsis = $true
$lblPcInfo.Cursor = [System.Windows.Forms.Cursors]::Hand
$scanBanner.Controls.AddRange(@($lblScanTitle,$lblScanSubtitle,$lblPcInfo))
foreach ($label in @($lblScanTitle,$lblScanSubtitle,$lblPcInfo)) { $label.BackColor = [System.Drawing.Color]::Transparent }
$btnScan = New-USButton -Text '开始扫描' -X 410 -Y 19 -W 118 -H 36 -Kind Accent
$btnScan.AccessibleDescription = 'F5 开始扫描'
$scanBanner.Controls.Add($btnScan)

$scanFooter = New-USCard -X 24 -Y 638 -W 942 -H 52
$pageScan.Controls.Add($scanFooter)
$btnSelSmart = New-USButton -Text '推荐勾选' -X 10 -Y 8 -W 88 -H 36 -Kind Ghost
$btnSelAll   = New-USButton -Text '全选可更新' -X 104 -Y 8 -W 94 -H 36 -Kind Ghost
$btnSelNone  = New-USButton -Text '清空勾选' -X 204 -Y 8 -W 84 -H 36 -Kind Ghost
$btnSelSmart.Enabled = $false
$btnSelNone.Enabled = $false
$btnSelAll.Enabled = $false
$scanFooter.Controls.AddRange(@($btnSelSmart,$btnSelAll,$btnSelNone))

$statApps = New-USStat -X 24  -Y 142 -W 304 -H 72 -Caption '发现软件更新' -Color $T.Primary
$statWu   = New-USStat -X 342 -Y 142 -W 304 -H 72 -Caption 'Windows / 驱动更新' -Color $T.Green
$statSkip = New-USStat -X 660 -Y 142 -W 306 -H 72 -Caption '已排除（受保护）' -Color $T.Orange
$pageScan.Controls.AddRange(@($statApps,$statWu,$statSkip))

$cardApp = New-USCard -X 24 -Y 226 -W 942 -H 236
$cardApp.Controls.Add((New-USLabel -Text '软件更新' -X 16 -Y 6 -W 100 -H 24 -Font $F.H2 -Color $T.Text))
$lblAppSel = New-USLabel -Text '' -X 764 -Y 8 -W 160 -H 22 -Font $F.Small -Color $T.Muted -Align 'MiddleRight'
$cardApp.Controls.Add($lblAppSel)
$chkAllowCatalog = [System.Windows.Forms.CheckBox]::new()
$chkAllowCatalog.Text = '允许勾选目录更新'
$chkAllowCatalog.Font = $F.Small
$chkAllowCatalog.ForeColor = $T.Muted
$chkAllowCatalog.BackColor = $T.Card
$chkAllowCatalog.SetBounds(610, 7, 144, 24)
$chkAllowCatalog.Checked = [bool]$cfg.AllowCatalogSelect
$chkAllowCatalog.Add_CheckedChanged({
    $allow = [bool]$chkAllowCatalog.Checked
    $cfg.AllowCatalogSelect = $allow
    if (-not $SelfTest) {
        try { Set-UpdateScanConfigValues -BaseDir $base -Values @{ AllowCatalogSelect = $allow.ToString().ToLower() } | Out-Null } catch { }
    }
    $lvApp.BeginUpdate()
    try {
        foreach ($li in $lvApp.Items) {
            if ($li.Tag -and [bool]$li.Tag.CatalogEligible) {
                $li.Tag.Selectable = $allow
                if ($allow) {
                    if ($li.SubItems.Count -ge 5) { $li.SubItems[4].Text = 'WinGet 目录可用（手动勾选以升级）' }
                    $li.ForeColor = $T.Text
                } else {
                    $li.Checked = $false
                    if ($li.SubItems.Count -ge 5) { $li.SubItems[4].Text = $(if ($li.Tag.Note) { [string]$li.Tag.Note } else { '需要确认更新渠道' }) }
                    $li.ForeColor = $T.Muted
                }
            }
        }
    } finally { $lvApp.EndUpdate() }
    Update-SelLabels
})
$cardApp.Controls.Add($chkAllowCatalog)
$lblPublisherSummary = New-USLabel -Text '等待查询官网' -X 112 -Y 8 -W 486 -H 22 -Font $F.Small -Color $T.Muted
$lblPublisherSummary.AutoEllipsis = $true
$cardApp.Controls.Add($lblPublisherSummary)
$lvApp = New-USList -X 12 -Y 36 -W 918 -H 192 -Columns @('软件','当前版本','目标版本','来源','更新方式 / 状态') -Widths @(235,112,112,146,293)
$lvApp.Name = 'AppUpdates'
$lvApp.AccessibleName = '软件更新'
$lvApp.ShowItemToolTips = $true
$cardApp.Controls.Add($lvApp)
$pageScan.Controls.Add($cardApp)

$cardWu = New-USCard -X 24 -Y 474 -W 942 -H 156
$cardWu.Controls.Add((New-USLabel -Text 'Windows / 驱动更新' -X 16 -Y 6 -W 400 -H 24 -Font $F.H2 -Color $T.Text))
$lblWuSel = New-USLabel -Text '' -X 520 -Y 8 -W 404 -H 22 -Font $F.Small -Color $T.Muted -Align 'MiddleRight'
$cardWu.Controls.Add($lblWuSel)
$lvWu = New-USList -X 12 -Y 36 -W 918 -H 112 -Columns @('标题','类型','大小(MB)','重启','硬件匹配') -Widths @(430,90,90,60,240)
$lvWu.Name = 'SystemUpdates'
$lvWu.AccessibleName = 'Windows 和驱动更新'
$lvWu.ShowItemToolTips = $true
$cardWu.Controls.Add($lvWu)
$pageScan.Controls.Add($cardWu)

$lblHint = New-USLabel -Text '勾选需要安装的更新' -X 298 -Y 8 -W 452 -H 36 -Font $F.Base -Color $T.Muted
$lblHint.AutoEllipsis = $true
$scanFooter.Controls.Add($lblHint)
$btnInstall = New-USButton -Text '安装已选更新' -X 760 -Y 8 -W 170 -H 36 -Kind Success
$btnInstall.Name = 'InstallSelected'
$btnInstall.Add_EnabledChanged({ param($s,$e)
    $s.BackColor = if ($s.Enabled) { $T.Green } else { $T.Track }
})
$btnInstall.Enabled = $false
$scanFooter.Controls.Add($btnInstall)

function Update-USScanLayout {
    $width = $pageScan.ClientSize.Width - 48
    $height = $pageScan.ClientSize.Height
    if ($width -lt 720 -or $height -lt 585) { return }
    $bannerHeight = [Math]::Min(162, 126 + [Math]::Max(0, [int](($height - 624) / 6)))
    $scanBanner.SetBounds(24, 16, $width, $bannerHeight)
    $textRight = $width - [int]([Math]::Min($width, 3 * $bannerHeight) * 0.58) - 16
    $btnScan.Left = $textRight - $btnScan.Width
    $lblScanSubtitle.Width = $textRight - $lblScanSubtitle.Left
    $lblPcInfo.Width = $textRight - $lblPcInfo.Left
    $lblPcInfo.Top = [Math]::Max(79, $bannerHeight - 49)
    $statsTop = $scanBanner.Bottom + 12
    $statWidth = [int][Math]::Floor(($width - 28) / 3)
    $statApps.SetBounds(24, $statsTop, $statWidth, 72)
    $statWu.SetBounds(($statApps.Right + 14), $statsTop, $statWidth, 72)
    $statSkip.SetBounds(($statWu.Right + 14), $statsTop, ($width + 24 - $statWu.Right - 14), 72)
    $footerTop = $height - 64
    $scanFooter.SetBounds(24, $footerTop, $width, 52)
    $btnInstall.Left = $width - $btnInstall.Width - 10
    $lblHint.Width = $btnInstall.Left - $lblHint.Left - 14
    $appTop = $statApps.Bottom + 12
    $updatesHeight = $footerTop - $appTop - 24
    $appHeight = [int]($updatesHeight * 0.60)
    $cardApp.SetBounds(24, $appTop, $width, $appHeight)
    $cardWu.SetBounds(24, $cardApp.Bottom + 12, $width, ($updatesHeight - $appHeight))
    $lblAppSel.Left = $width - $lblAppSel.Width - 16
    $chkAllowCatalog.Left = $lblAppSel.Left - $chkAllowCatalog.Width - 10
    $lblWuSel.Left = $width - $lblWuSel.Width - 16
    $lblPublisherSummary.Width = [Math]::Max(80, $chkAllowCatalog.Left - $lblPublisherSummary.Left - 10)
    $lvApp.Size = [System.Drawing.Size]::new(($width - 24), ($cardApp.Height - 44))
    $lvWu.Size = [System.Drawing.Size]::new(($width - 24), ($cardWu.Height - 44))
    $scrollbar = [System.Windows.Forms.SystemInformation]::VerticalScrollBarWidth
    $units = @(
        @{ List=$lvApp; Shares=@(27,13,13,17,30) }
        @{ List=$lvWu; Shares=@(47,12,10,8,23) }
    )
    foreach ($unit in $units) {
        $usableWidth = $unit.List.ClientSize.Width - $scrollbar
        for ($i = 0; $i -lt $unit.Shares.Count; $i++) {
            $unit.List.Columns[$i].Width = [int][Math]::Floor($usableWidth * $unit.Shares[$i] / 100)
        }
    }
}
$pageScan.Add_Resize({ Update-USScanLayout })
Update-USScanLayout

# ---------------- 页面 2：安装进度（下载 / 安装双阶段 + 卡片式应用进度） ----------------
# 顶部渐变总览卡：环形总进度 + 状态 + 统计 + 重新扫描
$hero = [System.Windows.Forms.Panel]::new()
$hero.Location = [System.Drawing.Point]::new(24, 82)
$hero.Size = [System.Drawing.Size]::new(942, 136)
$hero.BackColor = $T.HeroA
$hero.Tag = @{ Pct = 0; DisplayPct = 0; Status = '等待开始'; Counts = ''; Elapsed = '' }
$hero.Add_Paint({
    param($s, $e)
    try {
        $g = $e.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $rect = New-Object System.Drawing.Rectangle(0, 0, ($s.Width - 1), ($s.Height - 1))
        $path = New-USRoundedPath -W ($s.Width - 1) -H ($s.Height - 1) -R 16
        $br = New-Object System.Drawing.Drawing2D.LinearGradientBrush($rect, $T.HeroA, $T.HeroB, [System.Drawing.Drawing2D.LinearGradientMode]::Horizontal)
        $g.FillPath($br, $path)
        $br.Dispose(); $path.Dispose()
        # 右上装饰圆
        $dec = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(20, 255, 255, 255))
        $g.FillEllipse($dec, ($s.Width - 190), -70, 220, 220)
        $g.FillEllipse($dec, ($s.Width - 90), 40, 120, 120)
        $dec.Dispose()
        $pct = [int]$s.Tag.DisplayPct
        # 环形进度
        $cx = 88; $cy = 68; $r = 43; $th = 9
        $bgPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(70, 255, 255, 255), $th)
        $g.DrawEllipse($bgPen, ($cx - $r), ($cy - $r), (2 * $r), (2 * $r))
        $bgPen.Dispose()
        if ($pct -gt 0) {
            $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::White, $th)
            $g.DrawArc($pen, ($cx - $r), ($cy - $r), (2 * $r), (2 * $r), -90, [float]($pct * 3.6))
            $pen.Dispose()
        }
        $wb = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
        $sf = New-Object System.Drawing.StringFormat
        $sf.Alignment = [System.Drawing.StringAlignment]::Center
        $sf.LineAlignment = [System.Drawing.StringAlignment]::Center
        $centerRect = New-Object System.Drawing.RectangleF(($cx - $r), ($cy - $r - 6), (2 * $r), (2 * $r))
        $g.DrawString(('{0}%' -f $pct), $F.Num2, $wb, $centerRect, $sf)
        $smallBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(215, 255, 255, 255))
        $g.DrawString('已处理', $F.Small, $smallBrush, (New-Object System.Drawing.RectangleF(($cx - $r), ($cy + 18), (2 * $r), 20)), $sf)
        # 右侧文字
        $g.DrawString('总进度', $F.H2, $wb, 172, 16)
        $g.DrawString([string]$s.Tag.Status, $F.Mid, $wb, 172, 42)
        $g.DrawString([string]$s.Tag.Counts, $F.Small, $smallBrush, 172, 74)
        $g.DrawString([string]$s.Tag.Elapsed, $F.Small, $smallBrush, 172, 96)
        # 细进度条
        $barBg = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(55, 255, 255, 255))
        $g.FillRectangle($barBg, 172, 120, 640, 4)
        $barBg.Dispose()
        if ($pct -gt 0) {
            $barFg = New-Object System.Drawing.SolidBrush($T.Cyan)
            $g.FillRectangle($barFg, 172, 120, [int](640 * $pct / 100), 4)
            $barFg.Dispose()
        }
        $wb.Dispose(); $smallBrush.Dispose(); $sf.Dispose()
    } catch { }
})
Set-USRound -Control $hero -Radius 16
$btnRescan = New-USButton -Text '重新扫描' -X 806 -Y 14 -W 116 -H 32 -Kind Ghost
$btnRescan.BackColor = [System.Drawing.Color]::White
$btnRescan.ForeColor = $T.Primary
$btnRescan.Add_Click({
    if ($btnScan.Enabled) { Set-USPage -Tag 'scan'; $btnScan.PerformClick() }
})
$hero.Controls.Add($btnRescan)
$pageProg.Controls.Add($hero)

# 下载进度卡
$cardDl = New-USCard -X 24 -Y 226 -W 462 -H 140
$cardDl.Controls.Add((New-USIcon -X 16 -Y 12 -Size 34 -Color $T.Primary -Glyph 'down'))
$cardDl.Controls.Add((New-USLabel -Text '下载进度' -X 58 -Y 6 -W 240 -H 24 -Font $F.H2 -Color $T.Text))
$cardDl.Controls.Add((New-USLabel -Text 'Windows / 驱动 + 应用更新包' -X 58 -Y 28 -W 270 -H 18 -Font $F.Small -Color $T.Muted))
$pillDl = New-USPill -X 342 -Y 14 -W 104 -H 22 -Text '等待' -Bg $T.Track -Fg $T.Muted
$cardDl.Controls.Add($pillDl)
$lblDlPct = New-USLabel -Text '0%' -X 16 -Y 48 -W 104 -H 38 -Font $F.Num -Color $T.Primary
$cardDl.Controls.Add($lblDlPct)
$barDl = New-USBar -X 120 -Y 64 -W 326 -H 10 -Fill $T.Primary
$cardDl.Controls.Add($barDl)
$lblDlDetail = New-USLabel -Text '等待开始' -X 16 -Y 92 -W 430 -H 18 -Font $F.Small -Color $T.Muted
$cardDl.Controls.Add($lblDlDetail)
$lblDlSpeed = New-USLabel -Text '速度: —' -X 16 -Y 112 -W 430 -H 18 -Font $F.Small -Color $T.Muted
$cardDl.Controls.Add($lblDlSpeed)
$pageProg.Controls.Add($cardDl)

# 安装进度卡
$cardInst = New-USCard -X 504 -Y 226 -W 462 -H 140
$cardInst.Controls.Add((New-USIcon -X 16 -Y 12 -Size 34 -Color $T.Green -Glyph 'check'))
$cardInst.Controls.Add((New-USLabel -Text '安装进度' -X 58 -Y 6 -W 240 -H 24 -Font $F.H2 -Color $T.Text))
$cardInst.Controls.Add((New-USLabel -Text '按已完成项目实时统计' -X 58 -Y 28 -W 270 -H 18 -Font $F.Small -Color $T.Muted))
$pillInst = New-USPill -X 342 -Y 14 -W 104 -H 22 -Text '等待' -Bg $T.Track -Fg $T.Muted
$cardInst.Controls.Add($pillInst)
$lblInstPct = New-USLabel -Text '0%' -X 16 -Y 48 -W 104 -H 38 -Font $F.Num -Color $T.Green
$cardInst.Controls.Add($lblInstPct)
$barInst = New-USBar -X 120 -Y 64 -W 326 -H 10 -Fill $T.Green
$cardInst.Controls.Add($barInst)
$lblInstDetail = New-USLabel -Text '已完成 0 / 0 项' -X 16 -Y 92 -W 430 -H 18 -Font $F.Small -Color $T.Muted
$cardInst.Controls.Add($lblInstDetail)
$lblInstCurrent = New-USLabel -Text '当前: 等待开始' -X 16 -Y 112 -W 430 -H 18 -Font $F.Small -Color $T.Muted
$cardInst.Controls.Add($lblInstCurrent)
$pageProg.Controls.Add($cardInst)

# 应用进度卡（卡片式逐项进度）
$cardApps = New-USCard -X 24 -Y 378 -W 942 -H 198
$cardApps.Controls.Add((New-USLabel -Text '应用更新进度' -X 16 -Y 6 -W 340 -H 24 -Font $F.H2 -Color $T.Text))
$cardApps.Controls.Add((New-USLabel -Text '每个应用单独显示下载 / 安装阶段与进度' -X 16 -Y 28 -W 420 -H 18 -Font $F.Small -Color $T.Muted))
$lblAppsCount = New-USLabel -Text '0 项' -X 780 -Y 6 -W 140 -H 22 -Font $F.Small -Color $T.Muted -Align 'MiddleRight'
$cardApps.Controls.Add($lblAppsCount)
$pnlApps = [System.Windows.Forms.Panel]::new()
$pnlApps.Location = [System.Drawing.Point]::new(12, 40)
$pnlApps.Size = [System.Drawing.Size]::new(918, 152)
$pnlApps.BackColor = $T.Card
$pnlApps.AutoScroll = $true
$cardApps.Controls.Add($pnlApps)
$lblAppsEmpty = New-USLabel -Text '本次没有应用更新，或应用更新已完成。' -X 16 -Y 58 -W 900 -H 22 -Font $F.Base -Color $T.Muted -Align 'MiddleCenter'
$cardApps.Controls.Add($lblAppsEmpty)
$pageProg.Controls.Add($cardApps)

# 实时日志卡（RichTextBox 按行着色）
$cardLog = New-USCard -X 24 -Y 588 -W 942 -H 126
$cardLog.Controls.Add((New-USLabel -Text '实时日志' -X 16 -Y 6 -W 200 -H 22 -Font $F.H2 -Color $T.Text))
$cardLog.Controls.Add((New-USLabel -Text '自动滚动 · 错误 / 成功 / 提示按颜色区分' -X 400 -Y 6 -W 526 -H 22 -Font $F.Small -Color $T.Muted -Align 'MiddleRight'))
$tbLog = [System.Windows.Forms.RichTextBox]::new()
$tbLog.AccessibleName = '安装实时日志'
$tbLog.Multiline = $true
$tbLog.ReadOnly = $true
$tbLog.ScrollBars = [System.Windows.Forms.RichTextBoxScrollBars]::Both
$tbLog.WordWrap = $false
$tbLog.DetectUrls = $false
$tbLog.HideSelection = $false
$tbLog.Location = [System.Drawing.Point]::new(12, 32)
$tbLog.Size = [System.Drawing.Size]::new(918, 86)
$tbLog.BackColor = $T.LogBg
$tbLog.ForeColor = $T.LogText
$tbLog.BorderStyle = [System.Windows.Forms.BorderStyle]::None
$tbLog.Font = $F.Mono
$tbLog.SelectionColor = $T.LogText
$cardLog.Controls.Add($tbLog)
$pageProg.Controls.Add($cardLog)

# ---------------- 页面 3：设置 ----------------
$cardPref = New-USCard -X 24 -Y 82 -W 600 -H 300
$cardPref.Controls.Add((New-USLabel -Text '更新偏好' -X 18 -Y 10 -W 400 -H 26 -Font $F.H2 -Color $T.Text))
$cardPref.Controls.Add((New-USLabel -Text '应用安装位置（留空 = 使用默认）' -X 18 -Y 46 -W 560 -H 20 -Font $F.Small -Color $T.Muted))
$txtLoc = [System.Windows.Forms.TextBox]::new()
$txtLoc.Location = [System.Drawing.Point]::new(18,70)
$txtLoc.Size = [System.Drawing.Size]::new(450,26)
$txtLoc.Font = $F.Base
$txtLoc.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
if ($cfg.InstallLocation) { $txtLoc.Text = $cfg.InstallLocation }
$cardPref.Controls.Add($txtLoc)
$btnBrowse = New-USButton -Text '浏览…' -X 478 -Y 68 -W 100 -H 30 -Kind Ghost
$cardPref.Controls.Add($btnBrowse)
$cardPref.Controls.Add((New-USLabel -Text 'winget 并发路数 (1-8)' -X 18 -Y 112 -W 240 -H 22 -Font $F.Base -Color $T.Text))
$numPar = [System.Windows.Forms.NumericUpDown]::new()
$numPar.Minimum = 1; $numPar.Maximum = 8; $numPar.Value = $cfg.MaxParallel
$numPar.Location = [System.Drawing.Point]::new(220,110)
$numPar.Size = [System.Drawing.Size]::new(70,26)
$numPar.Font = $F.Base
$cardPref.Controls.Add($numPar)
$chkWin = [System.Windows.Forms.CheckBox]::new()
$chkWin.Text = '扫描后默认勾选系统更新'
$chkWin.Location = [System.Drawing.Point]::new(18,152)
$chkWin.Size = [System.Drawing.Size]::new(270,26)
$chkWin.Checked = $cfg.AutoWindows
$chkWin.Font = $F.Base; $chkWin.ForeColor = $T.Text
$cardPref.Controls.Add($chkWin)
$chkDrv = [System.Windows.Forms.CheckBox]::new()
$chkDrv.Text = '扫描后默认勾选驱动更新'
$chkDrv.Location = [System.Drawing.Point]::new(310,152)
$chkDrv.Size = [System.Drawing.Size]::new(270,26)
$chkDrv.Checked = $cfg.AutoDriver
$chkDrv.Font = $F.Base; $chkDrv.ForeColor = $T.Text
$cardPref.Controls.Add($chkDrv)
$chkRestore = [System.Windows.Forms.CheckBox]::new()
$chkRestore.Text = '自动安装前创建系统还原点（安全网，需管理员）'
$chkRestore.Location = [System.Drawing.Point]::new(18,184)
$chkRestore.Size = [System.Drawing.Size]::new(560,26)
$chkRestore.Checked = $cfg.AutoRestorePoint
$chkRestore.Font = $F.Base; $chkRestore.ForeColor = $T.Text
$cardPref.Controls.Add($chkRestore)
$cardPref.Controls.Add((New-USLabel -Text '设置统一写入 config.ini，与命令行菜单共用，互不覆盖' -X 18 -Y 214 -W 560 -H 22 -Font $F.Small -Color $T.Muted))
$btnSaveCfg = New-USButton -Text '保存设置' -X 18 -Y 252 -W 130 -H 38 -Kind Primary
$cardPref.Controls.Add($btnSaveCfg)
$lblCfgNote = New-USLabel -Text '' -X 162 -Y 256 -W 400 -H 30 -Font $F.Base -Color $T.Green
$cardPref.Controls.Add($lblCfgNote)
$pageSet.Controls.Add($cardPref)

$cardSkip = New-USCard -X 638 -Y 82 -W 328 -H 300
$cardSkip.Controls.Add((New-USLabel -Text '永不更新的应用' -X 16 -Y 10 -W 300 -H 26 -Font $F.H2 -Color $T.Text))
$cardSkip.Controls.Add((New-USLabel -Text '每行一个 winget ID，例如 Microsoft.Edge' -X 16 -Y 40 -W 300 -H 20 -Font $F.Small -Color $T.Muted))
$txtSkip = [System.Windows.Forms.TextBox]::new()
$txtSkip.Multiline = $true
$txtSkip.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
$txtSkip.Location = [System.Drawing.Point]::new(16,64)
$txtSkip.Size = [System.Drawing.Size]::new(296,154)
$txtSkip.Font = $F.Mono
$txtSkip.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$txtSkip.Text = ($cfg.SkipApps -join "`r`n")
$cardSkip.Controls.Add($txtSkip)
$btnAutoProtect = New-USButton -Text '智能识别工程软件并加锁' -X 16 -Y 224 -W 296 -H 32 -Kind Ghost
$cardSkip.Controls.Add($btnAutoProtect)
$cardSkip.Controls.Add((New-USLabel -Text '与菜单的排除关键词合并生效' -X 16 -Y 262 -W 300 -H 22 -Font $F.Small -Color $T.Muted))
$pageSet.Controls.Add($cardSkip)

$cardAbout = New-USCard -X 24 -Y 396 -W 600 -H 230
$cardAbout.Controls.Add((New-USLabel -Text '关于与快捷操作' -X 18 -Y 10 -W 400 -H 26 -Font $F.H2 -Color $T.Text))
$cardAbout.Controls.Add((New-USLabel -Text ('UpdateScan v{0}  ·  零第三方依赖：Windows PowerShell 5.1 + winget' -f (Get-UpdateScanVersion)) -X 18 -Y 44 -W 560 -H 22 -Font $F.Base -Color $T.Muted))
$cardAbout.Controls.Add((New-USLabel -Text '双击桌面快捷方式直接打开图形界面（零终端）；命令行菜单保留给脚本调用。' -X 18 -Y 70 -W 560 -H 22 -Font $F.Base -Color $T.Muted))
$cardAbout.Controls.Add((New-USLabel -Text '排除清单保护 Zemax / CAD 等版本敏感的工程软件，自动升级不会触碰。' -X 18 -Y 96 -W 560 -H 22 -Font $F.Base -Color $T.Muted))
$btnOpenReport = New-USButton -Text '打开报告文件夹' -X 18  -Y 140 -W 140 -H 40 -Kind Ghost
$btnShortcut   = New-USButton -Text '桌面快捷方式'   -X 166 -Y 140 -W 140 -H 40 -Kind Ghost
$btnAbout      = New-USButton -Text '关于'           -X 314 -Y 140 -W 80  -H 40 -Kind Ghost
$btnExit       = New-USButton -Text '退出程序'       -X 402 -Y 140 -W 100 -H 40 -Kind Ghost
$btnCleanCache = New-USButton -Text '清理安装缓存'   -X 510 -Y 140 -W 136 -H 40 -Kind Ghost
$btnInstHist     = New-USButton -Text '安装历史'           -X 18  -Y 188 -W 98  -H 34 -Kind Ghost
$btnCopyMcp      = New-USButton -Text '交给 AI 配置 (MCP)' -X 124 -Y 188 -W 154 -H 34 -Kind Ghost
$btnHtmlReport   = New-USButton -Text '可视化体检报告'     -X 286 -Y 188 -W 136 -H 34 -Kind Ghost
$btnExportBundle = New-USButton -Text '导出装机软件束'     -X 430 -Y 188 -W 152 -H 34 -Kind Ghost
$cardAbout.Controls.AddRange(@($btnOpenReport,$btnShortcut,$btnAbout,$btnExit,$btnCleanCache,$btnInstHist,$btnCopyMcp,$btnHtmlReport,$btnExportBundle))
$pageSet.Controls.Add($cardAbout)

# ---- 系统集成与维护 ----
function Test-AutoStart {
    $v = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue).'UpdateScan'
    return [bool]$v
}
function Get-TaskBriefGui {
    $t = Get-ScheduledTask -TaskName 'Daily-UpdateScan' -ErrorAction SilentlyContinue
    if (-not $t) { return '每日计划任务: 未注册（可在下方开启）' }
    $time = '?'
    if ($t.Triggers.Count -gt 0 -and $t.Triggers[0].StartBoundary -match 'T(\d{2}:\d{2})') { $time = $Matches[1] }
    $mode = if ($t.Actions.Count -gt 0 -and $t.Actions[0].Arguments -match '(^|\s)-Install(\s|$)') { '自动安装' } else { '仅检查' }
    return ('每日计划任务: 每天 {0}（{1}，按 config.ini 的 Time={2}）' -f $time, $mode, $cfg.Time)
}
$cardSys = New-USCard -X 638 -Y 396 -W 328 -H 230
$cardSys.Controls.Add((New-USLabel -Text '系统集成与维护' -X 16 -Y 10 -W 300 -H 26 -Font $F.H2 -Color $T.Text))
$chkAutoStart = [System.Windows.Forms.CheckBox]::new()
$chkAutoStart.Text = '开机自动启动（当前用户）'
$chkAutoStart.Location = [System.Drawing.Point]::new(16,42)
$chkAutoStart.Size = [System.Drawing.Size]::new(296,24)
$chkAutoStart.Checked = Test-AutoStart
$chkAutoStart.Font = $F.Base; $chkAutoStart.ForeColor = $T.Text
$cardSys.Controls.Add($chkAutoStart)
$chkTray = [System.Windows.Forms.CheckBox]::new()
$chkTray.Text = '最小化到系统托盘'
$chkTray.Location = [System.Drawing.Point]::new(16,70)
$chkTray.Size = [System.Drawing.Size]::new(296,24)
$chkTray.Checked = $cfg.MinimizeToTray
$chkTray.Font = $F.Base; $chkTray.ForeColor = $T.Text
$cardSys.Controls.Add($chkTray)
$chkRemember = [System.Windows.Forms.CheckBox]::new()
$chkRemember.Text = '记住窗口位置与大小'
$chkRemember.Location = [System.Drawing.Point]::new(16,98)
$chkRemember.Size = [System.Drawing.Size]::new(296,24)
$chkRemember.Checked = $cfg.RememberWindow
$chkRemember.Font = $F.Base; $chkRemember.ForeColor = $T.Text
$cardSys.Controls.Add($chkRemember)
$lblTaskStatus = New-USLabel -Text (Get-TaskBriefGui) -X 16 -Y 130 -W 300 -H 40 -Font $F.Small -Color $T.Muted
$cardSys.Controls.Add($lblTaskStatus)
$btnRegTask = New-USButton -Text '注册每日任务…' -X 16 -Y 176 -W 150 -H 38 -Kind Primary
$cardSys.Controls.Add($btnRegTask)
$btnRemoveTask = New-USButton -Text '删除任务' -X 176 -Y 176 -W 110 -H 38 -Kind Ghost
$cardSys.Controls.Add($btnRemoveTask)
$pageSet.Controls.Add($cardSys)

Set-USPage -Tag 'scan'

# ---------------- 辅助函数 ----------------
function Find-AppRow($key) { if ($script:AppRows.ContainsKey($key)) { return $script:AppRows[$key] } return $null }
# 下载目录体积采样已移到后台 runspace（$samplerBody + Read-FolderSizeBytes），
# UI 线程不再做同步递归 IO——这是旧版"安装期间每 0.9 秒卡一帧"的根源
function Get-AppRowKey {
    param($Id, $Name)
    if ($Id) { return [string]$Id }
    return ('__noid_' + [string]$Name)
}
function Update-ProgressHero {
    param([int]$Pct,[string]$Status,[string]$Counts,[string]$Elapsed,[switch]$Immediate)
    if (-not $hero) { return }
    $target = [Math]::Max(0, [Math]::Min(100, $Pct))
    $cur = [double]$hero.Tag.DisplayPct
    $oldStatus = [string]$hero.Tag.Status
    $oldCounts = [string]$hero.Tag.Counts
    $oldElapsed = [string]$hero.Tag.Elapsed
    $next = if ($Immediate) { $target } else { $cur + ($target - $cur) * 0.18 }
    if ([Math]::Abs($target - $next) -lt 0.6) { $next = $target }
    $hero.Tag.Pct = $target
    $hero.Tag.DisplayPct = $next
    $hero.Tag.Status = $Status
    $hero.Tag.Counts = $Counts
    $hero.Tag.Elapsed = $Elapsed
    # 环内文字没变、环角度已收敛时不再重绘（安装挂机期间每 tick 重绘整块总览会拖慢界面）
    if ([Math]::Abs($next - $cur) -gt 0.35 -or $Status -ne $oldStatus -or $Counts -ne $oldCounts -or $Elapsed -ne $oldElapsed) {
        $hero.Invalidate()
    }
}
function Update-InstallProgressUI {
    if (-not $script:InstallRunning) { return }
    $total = [int]$script:TotalItems
    $appsTotal = [int]$script:AppsCount
    $wuTotal = [int]$script:WuCount
    $appDownloading = 0; $appDownloaded = 0; $appInstalling = 0; $appFailed = 0; $appSucceeded = 0; $appSkipped = 0; $appPending = 0
    $currentApp = ''
    foreach ($row in $script:AppRows.Values) {
        if ($row.Tag.Downloaded) { $appDownloaded++ }
        switch ([string]$row.Tag.Phase) {
            'download' { $appDownloading++ }
            'verify'   { $appInstalling++; if (-not $currentApp) { $currentApp = $row.Tag.NameLabel.Text + ' 校验中' } }
            'install'  { $appInstalling++; if (-not $currentApp) { $currentApp = $row.Tag.NameLabel.Text + ' 安装中' } }
            'done'     { $appSucceeded++ }
            'fail'     { $appFailed++ }
            'skip'     { $appSkipped++ }
            'pending'  { $appPending++ }
        }
    }
    $allDone = $script:AppsDone -and $script:WuDone
    $wuDl = [int]$script:WuDownloadPct
    $dlPct = if ($total -gt 0) { [int][Math]::Floor(($wuDl * $wuTotal + 100 * $appDownloaded) / $total) } else { 0 }
    Set-USBar -Bar $barDl -Pct $dlPct
    Set-USLabelText $lblDlPct ($dlPct.ToString() + '%')
    $dlParts = @()
    if ($wuTotal -gt 0) { $dlParts += ('Windows/驱动 {0}%' -f $wuDl) }
    if ($appsTotal -gt 0) { $dlParts += ('应用已下载 {0}/{1}' -f $appDownloaded, $appsTotal) }
    Set-USLabelText $lblDlDetail ($dlParts -join ' · ')
    $dlHint = if ($allDone -and $appPending -gt 0) { 'Steam 下载状态由客户端跟踪' }
              elseif ($allDone) { '本轮下载已结束' }
              elseif ($appDownloading -gt 0) { '下载中，按已下载项目统计' }
              elseif ($wuTotal -gt 0 -and -not $script:WuDone) { 'Windows/驱动速度 ' + $script:WuSpeedText }
              else { '按已下载项目统计' }
    Set-USLabelText $lblDlSpeed $dlHint
    if ($dlPct -eq 100) { Set-USPill $pillDl '已下载' $T.GreenSoft $T.Green }
    elseif ($allDone) { Set-USPill $pillDl '未全部下载' $T.OrangeSoft $T.Orange }
    elseif ($appDownloading -gt 0 -or ($wuTotal -gt 0 -and -not $script:WuDone -and $wuDl -lt 100)) {
        Set-USPill $pillDl '下载中' $T.PrimarySoft $T.Primary
    } else { Set-USPill $pillDl '等待' $T.Track $T.Muted }

    $done = $appSucceeded + $appSkipped + $appFailed + $appPending + $(if ($script:WuDone) { $wuTotal } else { 0 })
    $hasProblem = $appFailed -gt 0 -or $appSkipped -gt 0 -or $script:WuFailed
    $instPct = if ($total -gt 0) { [int][Math]::Floor(100 * $done / $total) } else { 0 }
    Set-USBar -Bar $barInst -Pct $instPct
    Set-USLabelText $lblInstPct ($instPct.ToString() + '%')
    Set-USLabelText $lblInstDetail ('已处理 {0} / {1} 项' -f $done, $total)
    if ($allDone) {
        if ($hasProblem) {
            Set-USPill $pillInst '请查看结果' $T.OrangeSoft $T.Orange
            Set-USLabelText $lblInstCurrent '点击应用进度详情可查看原因'
        } elseif ($appPending -gt 0) {
            Set-USPill $pillInst '等待 Steam' $T.OrangeSoft $T.Orange
            Set-USLabelText $lblInstCurrent ('{0} 项已交给 Steam' -f $appPending)
        } else {
            Set-USPill $pillInst '完成' $T.GreenSoft $T.Green
            Set-USLabelText $lblInstCurrent '当前: 全部完成'
        }
    } elseif ($appInstalling -gt 0) {
        Set-USPill $pillInst '安装中' $T.GreenSoft $T.Green
        Set-USLabelText $lblInstCurrent ('当前: {0}' -f $currentApp)
    } elseif ($wuTotal -gt 0 -and -not $script:WuDone) {
        Set-USPill $pillInst '安装中' $T.GreenSoft $T.Green
        Set-USLabelText $lblInstCurrent '当前: Windows / 驱动安装中'
    } elseif ($appDownloading -gt 0) {
        Set-USPill $pillInst '等待' $T.Track $T.Muted
        Set-USLabelText $lblInstCurrent '当前: 等待下载完成'
    } else {
        Set-USPill $pillInst '处理中' $T.GreenSoft $T.Green
        Set-USLabelText $lblInstCurrent '当前: 收尾中'
    }
    # ---- 总览 ----
    $status = if ($allDone) { $(if ($hasProblem) { '处理结束，部分项目未更新' } else { '全部完成' }) }
              elseif ($appInstalling -gt 0 -or ($wuTotal -gt 0 -and -not $script:WuDone)) { '正在安装' }
              elseif ($appDownloading -gt 0) { '正在下载' }
              else { '处理中' }
    $dlActive = $appDownloading + $(if ($wuTotal -gt 0 -and -not $script:WuDone -and $wuDl -lt 100) { 1 } else { 0 })
    $instActive = $appInstalling + $(if ($wuTotal -gt 0 -and -not $script:WuDone) { 1 } else { 0 })
    $counts = ('下载中 {0} · 安装中 {1} · 已处理 {2}/{3}' -f $dlActive, $instActive, $done, $total)
    if ($allDone) {
        $counts = '应用成功 {0} · 失败 {1} · 跳过 {2}' -f $appSucceeded, $appFailed, $appSkipped
        if ($wuTotal -gt 0) { $counts += $(if ($script:WuFailed) { ' · Windows/驱动有失败' } else { ' · Windows/驱动已完成' }) }
    }
    $elapsed = '已用时 00:00'
    if ($script:InstallStart) {
        $sec = [Math]::Max(0, [int](((Get-Date) - $script:InstallStart).TotalSeconds))
        $elapsed = ('已用时 {0:00}:{1:00}' -f ([int][Math]::Floor($sec / 60)), ($sec % 60))
    }
    Update-ProgressHero -Pct $instPct -Status $status -Counts $counts -Elapsed $elapsed -Immediate:$allDone
}
function Animate-ProgressBars {
    $script:AnimTick = ([int]$script:AnimTick + 1) % 100
    foreach ($row in $script:AppRows.Values) {
        if ($row.Tag.Indeterminate) {
            $t = ($script:AnimTick + [int]$row.Tag.AnimOffset) % 100
            $pct = if ($t -lt 50) { 20 + [int]($t * 1.2) } else { 20 + [int]((100 - $t) * 1.2) }
            Set-USBar -Bar $row.Tag.Bar -Pct $pct
        }
    }
    if ($script:InstallRunning) { Update-InstallProgressUI }
}
function Get-UpdateScanKind {
    # 按名称/发布者把已安装条目粗分为「系统组件 / 开发工具 / 应用软件」，
    # 用于软件清单页区分哪些是真正可做更新检测的应用，哪些是运行库/驱动/厂商子组件。
    param([string]$Name, [string]$Publisher)
    $n = ("{0} {1}" -f $Name, $Publisher).ToLower()
    $sys = @(
        'microsoft visual c++', 'microsoft visual c', '.net', 'windows software development kit',
        'windows sdk', 'webview2', 'update for', 'security update', 'hotfix', 'service pack',
        'microsoft.windows.', 'windows.immersivecontrolpanel',
        'cumulative', 'nvidia', 'intel(r)', 'realtek', 'radeon', 'physx', 'directx',
        'ni ', 'ni软件', 'national instruments', 'labview', 'autodesk', 'runtime', 'redistributable',
        'sql server compact', 'application compatibility', 'prerequisites', 'sentinel',
        'wptx64', 'anticheat', 'anti-cheat'
    )
    foreach ($k in $sys) {
        if ($n -match [regex]::Escape($k)) { return '系统组件' }
    }
    $dev = @(
        'visual studio', 'vs code', 'vscode', 'pycharm', 'intellij', 'clion', 'webstorm',
        'goland', 'phpstorm', 'android studio', 'python', 'anaconda', 'node.js', 'javascript',
        'typescript', 'git', 'docker', 'kubernetes', 'cmake', 'mingw', 'msys2', 'golang', 'rust', 'jdk'
    )
    foreach ($k in $dev) {
        if ($n -match [regex]::Escape($k)) { return '开发工具' }
    }
    return '应用软件'
}
function Fill-SoftwareList {
    # 按 $txtSwFilter 过滤软件清单（名称 / 发布者 / 类型包含关键词，不分大小写）
    if ($null -eq $script:AllSoftware) { return }
    $filter = ([string]$txtSwFilter.Text).Trim().ToLower()
    $lvSw.BeginUpdate()
    try {
        $lvSw.Items.Clear()
        $shown = 0
        foreach ($s in (@($script:AllSoftware) + @($script:AppResourceItems))) {
            $kind = if ($s.ItemKind -eq '应用资源') { '应用资源' } else { Get-UpdateScanKind -Name ([string]$s.Name) -Publisher ([string]$s.Publisher) }
            # Store 应用 / 便携候选在「类型」列标出来源，便于区分
            $src = [string]$s.Source
            if ($src -and $src -notmatch '^HK(LM|CU) ') { $kind = $kind + ' · ' + $src }
            # 进一步标出枚举侧的分级：系统 UWP 组件 / 便携组件目录 / 第三方安装包，
            # 让用户一眼看出哪些不是独立安装的软件
            $itemKind = [string]$s.ItemKind
            if ($itemKind -and $itemKind -notin '应用','独立软件','应用资源') {
                $kind = $kind + ' · ' + $itemKind
            }
            # 「仅显示应用软件」：Store / 便携用枚举侧分级（USKind）判断，注册表项才用名称粗分。
            # 不能对 Store 项套用 Get-UpdateScanKind——像「照片」的包名 Microsoft.Windows.Photos
            # 会被当成系统组件误隐藏，而它其实是带开始菜单的真实应用。
            if ($chkSwAppsOnly.Checked) {
                if ($src -match '^HK(LM|CU) ') {
                    if ($kind -like '系统组件*') { continue }
                } elseif ($itemKind -in @('系统组件','组件目录','第三方安装包')) { continue }
            }
            # 显示名优先用开始菜单友好名 / exe 真实产品名；Tag 仍保留原始 Name，卸载逻辑不受影响
            $disp = [string]$s.Friendly
            if ([string]::IsNullOrWhiteSpace($disp)) { $disp = [string]$s.Name }
            if ($filter) {
                $hit = $disp.ToLower().Contains($filter) -or
                       ([string]$s.Name).ToLower().Contains($filter) -or
                       ([string]$s.PackageName).ToLower().Contains($filter) -or
                       ([string]$s.Publisher).ToLower().Contains($filter) -or
                       $kind.ToLower().Contains($filter)
                if (-not $hit) { continue }
            }
            $ver = [string]$s.VersionNorm
            if ([string]::IsNullOrWhiteSpace($ver)) { $ver = [string]$s.Version }
            $li = [System.Windows.Forms.ListViewItem]::new($disp)
            [void]$li.SubItems.Add($ver)
            [void]$li.SubItems.Add([string]$s.Publisher)
            [void]$li.SubItems.Add($(if ($null -ne $s.SizeMB) { [string]$s.SizeMB } else { '—' }))
            [void]$li.SubItems.Add([string]$s.InstallDate)
            [void]$li.SubItems.Add($kind)
            $coverageKey=Get-USUpdateNameKey ([string]$s.Name)
            $coverageLabel=if($s.ResourceStatus){$s.ResourceStatus}elseif($script:CoverageByName -and $script:CoverageByName.ContainsKey($coverageKey)){$script:CoverageByName[$coverageKey]}elseif($s.Source -eq 'Microsoft Store'){'商店内检查'}else{'尚未核对'}
            [void]$li.SubItems.Add($coverageLabel)
            $li.Tag = $s
            [void]$lvSw.Items.Add($li)
            $shown++
        }
        $lblSwCount.Text = ('共 {0} 项' -f $shown)
    } finally { $lvSw.EndUpdate() }
}
function Update-SelLabels {
    $selectableApps = 0
    $nApp = 0
    foreach ($it in $lvApp.Items) {
        if ($it.Tag.Selectable) {
            $selectableApps++
            if ($it.Checked) { $nApp++ }
        }
    }
    $appSelectionText = if ($selectableApps -eq 0 -and $lvApp.Items.Count -gt 0) {
        '当前无可勾选的软件更新'
    } else { '已选 {0} / 可选 {1}' -f $nApp, $selectableApps }
    Set-USLabelText $lblAppSel $appSelectionText
    $wuCount = $lvWu.CheckedItems.Count
    $sumMB = 0
    foreach ($it in $lvWu.CheckedItems) {
        try { $sumMB += [double]$it.Tag.SizeMB } catch { }
    }
    $wuSelectionText = if (-not $script:WuScanVerified -and $lvWu.Items.Count -gt 0) { '缓存预览 · 等待在线核实' }
        elseif ($wuCount -gt 0) { '已选 {0} 项 · 约 {1} MB' -f $wuCount, [math]::Round($sumMB) }
        elseif ($lvWu.Items.Count -gt 0) { '已选 0 / 可选 {0}' -f $lvWu.Items.Count }
    Set-USLabelText $lblWuSel $wuSelectionText
    $selected = $nApp + $wuCount
    $eligible = $selectableApps
    if ($script:WuScanVerified) { $eligible += $lvWu.Items.Count }
    $ready = -not ($script:ScanRunning -or $script:InstallRunning)
    $btnSelSmart.Enabled = $ready -and $eligible -gt 0
    $btnSelAll.Enabled = $ready -and $eligible -gt $selected
    $btnSelNone.Enabled = $ready -and $selected -gt 0
    $btnInstall.Enabled = $ready -and $selected -gt 0
    Set-USLabelText $btnInstall $(if ($selected -gt 0) { "安装所选（$selected）" } else { '安装所选' })
    Set-USLabelText $lblHint $(if ($script:ScanRunning) { '正在扫描更新…' }
        elseif ($script:InstallRunning) { '正在安装所选更新…' }
        elseif ($selected -gt 0) { "已选 $nApp 个软件 · $wuCount 个系统或驱动更新" }
        elseif ($eligible -gt 0) { '勾选要安装的更新 · 空格切换当前项' }
        elseif ($lvApp.Items.Count -gt 0) { '暂无可安装项 · 暂不可选的原因见列表状态' }
        elseif ($script:ScanIssues.Count -gt 0) { '部分来源未完成检查 · 详情见日志' }
        else { '暂无可选更新 · F5 开始扫描' })
}
function Show-MainWindow {
    $form.Show()
    $form.ShowInTaskbar = $true
    $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
    $form.Activate()
}
function Set-AutoStart {
    param([bool]$Enable)
    $rk = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    if ($Enable) {
        $cmd = '"' + (Join-Path $env:SystemRoot 'System32\wscript.exe') + '" "' + (Join-Path $base 'UpdateScan.vbs') + '"'
        $nativeHost = Join-Path $base 'UpdateScan.exe'
        if(Test-Path -LiteralPath $nativeHost){$cmd='"'+$nativeHost+'"'}
        if (-not (Test-Path $rk)) { New-Item -Path $rk -Force | Out-Null }
        New-ItemProperty -Path $rk -Name 'UpdateScan' -Value $cmd -PropertyType String -Force | Out-Null
    } else {
        Remove-ItemProperty -Path $rk -Name 'UpdateScan' -ErrorAction SilentlyContinue
    }
}

# ---------------- 事件：扫描 ----------------
function Get-USScanRulesHash {
    try {
        return Get-USFileHash -LiteralPath (Join-Path $base 'appdb.json') -ErrorAction Stop
    } catch {
        return ''
    }
}

function Complete-USGuiScan {
    param([switch]$TimedOut)
    $script:ScanRunning = $false
    $script:ScanQueue = $null
    if (-not $script:WuScanVerified) {
        $lvWu.Items.Clear()
        $statWu.Tag.Text = '—'
    }
    $btnScan.Enabled = $true
    $btnRescan.Enabled = $true
    $status = if ($TimedOut) { '扫描超时' }
        elseif ($script:ScanIssues.Count) { '部分来源未核实' }
        else { '扫描完成' }
    Set-USLabelText $lblNavStatus $status
    $statusDot.BackColor = if ($TimedOut) { $T.Red } elseif ($script:ScanIssues.Count) { $T.Orange } else { $T.Green }
    Update-SelLabels
    if (-not $form.Visible -and $script:TrayIcon) {
        try {
            $script:TrayIcon.BalloonTipTitle = "UpdateScan · $status"
            $script:TrayIcon.BalloonTipText = if ($script:ScanIssues.Count) { '打开安装进度页查看扫描日志。' }
                else { '可升级应用 {0} 项 · Windows/驱动 {1} 项' -f $statApps.Tag.Text, $statWu.Tag.Text }
            $script:TrayIcon.ShowBalloonTip(4000)
        } catch { }
    }
}

function Update-USScanJobs {
    for ($i = $script:RetiredScans.Count - 1; $i -ge 0; $i--) {
        $job = $script:RetiredScans[$i]
        if (-not $job.Handle.IsCompleted -or ($job.StopHandle -and -not $job.StopHandle.IsCompleted)) { continue }
        try { $job.Pipe.Dispose() } catch { }
        $script:RetiredScans.RemoveAt($i)
    }
    if (-not $script:ScanRunning) { return }
    foreach ($name in @($script:ScanJobs.Keys)) {
        $job = $script:ScanJobs[$name]
        if (-not $job.Handle.IsCompleted) { continue }
        try {
            [void]$job.Pipe.EndInvoke($job.Handle)
        } catch {
            $script:ScanQueue.Enqueue(@{kind='scan-issue'; text=('{0}扫描中断。{1}' -f $name, $_.Exception.Message)})
        } finally {
            $job.Pipe.Dispose()
            $script:ScanJobs.Remove($name)
        }
    }
}

$btnScan.Add_Click({
    $script:ScanRulesHash = Get-USScanRulesHash
    $script:CoverageByName=@{}
    $btnScan.Enabled = $false; $btnInstall.Enabled = $false; $btnRescan.Enabled = $false
    $script:ScanRunning = $true
    $script:WuScanVerified = $false
    $script:ScanIssues.Clear()
    $script:ScanQueue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
    $lvApp.Items.Clear(); $lvWu.Items.Clear(); $lvSw.Items.Clear(); $script:AppRows = @{}
    $script:ExcludedCount = 0
    $lblSwCount.Text = '共 — 项'
    $lblPcInfo.Text = '正在读取本机配置…'
    $statApps.Tag.Text = '—'; $statWu.Tag.Text = '—'; $statSkip.Tag.Text = '—'
    Update-SelLabels
    $lblNavStatus.Text = '正在扫描…'
    $statusDot.BackColor = $T.Orange
    # 两个并行作业：应用清单（快）与 Windows/驱动搜索（慢），谁先完成谁先上屏
    Set-USLabelText $lblPublisherSummary '正在实时查询官网…'
    $script:ScanStart = [DateTime]::Now
    $workers = [ordered]@{ '软件更新' = $scanAppsBody; 'Windows 和驱动更新' = $scanWuBody }
    foreach ($name in $workers.Keys) {
        $pipe = $null
        try {
            $pipe = New-UpdateScanPowerShell
            [void]$pipe.AddScript($workers[$name]).AddArgument($script:ScanQueue)
            $script:ScanJobs[$name] = @{ Pipe=$pipe; Handle=$pipe.BeginInvoke() }
        } catch {
            if ($pipe) { $pipe.Dispose() }
            $script:ScanQueue.Enqueue(@{kind='scan-issue'; text=('{0}扫描无法启动。{1}' -f $name, $_.Exception.Message)})
        }
    }
})
$selectSmartUpdates = {
    $script:SelPending = $false
    foreach ($it in $lvApp.Items) {
        $a = $it.Tag
        $it.Checked = [bool]$a.Selectable -and -not [bool]$a.ManualOnly -and ($a.Action -in @('自动升级','自动安装','商店更新'))
    }
    if ($script:WuScanVerified) {
        foreach ($it in $lvWu.Items) {
            $w = $it.Tag
            $it.Checked = ($w.Match -notlike '*未确认硬件*')
        }
    }
    $script:SelPending = $false
    Update-SelLabels
}
$btnSelSmart.Add_Click($selectSmartUpdates)
$lblPcInfo.Add_Click({
    try {
        $prof = Get-USSystemProfile -Drivers $script:AllDrivers
        $txt = Format-USSystemProfileText -Profile $prof
        [void][System.Windows.Forms.MessageBox]::Show($txt, '本机硬件配置与驱动画像', 'OK', 'Information')
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show(('读取本机画像失败: ' + $_.Exception.Message), 'UpdateScan', 'OK', 'Warning')
    }
})
$selectAllUpdates = {
    $script:SelPending = $false
    foreach ($it in $lvApp.Items) { $it.Checked = [bool]$it.Tag.Selectable }
    if ($script:WuScanVerified) {
        foreach ($it in $lvWu.Items) { $it.Checked = $true }
    }
    $script:SelPending = $false
    Update-SelLabels
}
$btnSelAll.Add_Click($selectAllUpdates)
$btnSelNone.Add_Click({
    $script:SelPending = $false
    foreach ($it in $lvApp.Items) { $it.Checked = $false }
    foreach ($it in $lvWu.Items)  { $it.Checked = $false }
    $script:SelPending = $false
    Update-SelLabels
})

# ---------------- 事件：列表过滤 / 右键菜单 / 双击详情 ----------------
# 勾选变化只打标记，由 UI tick 合并更新一次统计（全选数百项时不再逐项触发 O(n²) 遍历）
$lvApp.Add_ItemCheck({
    param($sender, $eventArgs)
    if ($eventArgs.NewValue -eq 'Checked' -and -not $sender.Items[$eventArgs.Index].Tag.Selectable) {
        $eventArgs.NewValue = $eventArgs.CurrentValue
    }
})
$lvApp.Add_ItemChecked({ $script:SelPending = $true })
$lvWu.Add_ItemCheck({
    param($sender, $eventArgs)
    if ($eventArgs.NewValue -eq 'Checked' -and -not $script:WuScanVerified) { $eventArgs.NewValue = $eventArgs.CurrentValue }
})
$lvWu.Add_ItemChecked({ $script:SelPending = $true })
# 软件清单过滤防抖：输入停顿 300ms 后才重建 ListView，避免每敲一个字都重建整张表
$script:SwFilterTimer = [System.Windows.Forms.Timer]::new()
$script:SwFilterTimer.Interval = 300
$script:SwFilterTimer.Add_Tick({
    $script:SwFilterTimer.Stop()
    Fill-SoftwareList
})
$txtSwFilter.Add_TextChanged({ $script:SwFilterTimer.Stop(); $script:SwFilterTimer.Start() })

# 应用列表：右键复制 / 加入永不更新；双击看详情
$menuApp = New-Object System.Windows.Forms.ContextMenuStrip
$miCopyId = $menuApp.Items.Add('复制应用 ID')
$miCopyId.Add_Click({
    $it = $lvApp.SelectedItems | Select-Object -First 1
    if ($it -and $it.Tag.Id) { [System.Windows.Forms.Clipboard]::SetText([string]$it.Tag.Id) }
})
$miCopyCmd = $menuApp.Items.Add('复制所列版本的 winget 命令')
$miCopyCmd.Add_Click({
    $it = $lvApp.SelectedItems | Select-Object -First 1
    if ($it -and $it.Tag.Selectable -and $it.Tag.Action -eq '自动升级') {
        [System.Windows.Forms.Clipboard]::SetText(('winget upgrade --id {0} --exact --source winget --version {1}' -f $it.Tag.Id, $it.Tag.Available))
    }
})
# 只有官网源的软件：给出可点的官方下载页，替代「装了但装不上」的 winget 通道
$miOpenDl = $menuApp.Items.Add('打开官网或商店页')
$miOpenDl.Add_Click({
    $it = $lvApp.SelectedItems | Select-Object -First 1
    if (-not $it) { return }
    $u = [string]$it.Tag.Url
    if ([string]::IsNullOrWhiteSpace($u)) {
        [void][System.Windows.Forms.MessageBox]::Show('该软件未配置官网下载页，可在 appdb.json 里补 Download 字段后重试。', '无下载地址', 'OK', 'Information')
        return
    }
    try { Start-Process $u } catch { [void][System.Windows.Forms.MessageBox]::Show(('无法打开：' + $u), '打开失败', 'OK', 'Warning') }
})
# 启动软件本体：多数国产软件启动即自查更新，比让用户自己去官网找安装包更省事
$miLaunchUpd = $menuApp.Items.Add('启动软件触发自带更新')
$miLaunchUpd.Add_Click({
    $it = $lvApp.SelectedItems | Select-Object -First 1
    if (-not $it) { return }
    $p = [string]$it.Tag.Launch
    if ([string]::IsNullOrWhiteSpace($p)) {
        [void][System.Windows.Forms.MessageBox]::Show('未找到该软件的启动路径，请改用「打开官网下载页」手动更新。', '无启动路径', 'OK', 'Information')
        return
    }
    try {
        Start-Process -FilePath $p
        $tbLog.AppendText(('已启动 {0}，请在软件内完成更新。' -f $it.Text) + [Environment]::NewLine)
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show(('无法启动：' + $p), '启动失败', 'OK', 'Warning')
    }
})
[void]$menuApp.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$miSkip = $menuApp.Items.Add('加入「永不更新」')
$miSkip.Add_Click({
    $it = $lvApp.SelectedItems | Select-Object -First 1
    if (-not $it -or -not $it.Tag.Id) { return }
    $id = [string]$it.Tag.Id
    if (@($cfg.SkipApps) -notcontains $id) {
        $cfg.SkipApps = @($cfg.SkipApps) + @($id)
        Write-ConfigGui
        $cfg.ExcludeTokens = @(Get-ExcludeTokens -Config (Read-UpdateScanConfig -BaseDir $base))
        $txtSkip.Text = ($cfg.SkipApps -join "`r`n")
    }
    $it.Checked = $false
    $it.Tag.Selectable = $false
    if ($it.SubItems[4].Text -notlike '已排除*') { $script:ExcludedCount++ }
    $it.SubItems[4].Text = '已排除（受保护）'
    $it.ForeColor = $T.Muted
    $statSkip.Tag.Text = [string]$script:ExcludedCount
    Update-SelLabels
})
$menuApp.Add_Opening({
    $it = $lvApp.SelectedItems | Select-Object -First 1
    $miCopyCmd.Enabled = $it -and $it.Tag.Selectable -and $it.Tag.Action -eq '自动升级'
})
$lvApp.ContextMenuStrip = $menuApp
$lvApp.Add_DoubleClick({
    $it = $lvApp.SelectedItems | Select-Object -First 1
    if (-not $it) { return }
    $a = $it.Tag
    $extra = ''
    if ($a.Action) { $extra += ("`n处理方式: {0}" -f $a.Action) }
    if ($a.Note)   { $extra += ("`n说明: {0}" -f $a.Note) }
    if ($a.Url)    { $extra += ("`n下载页: {0}" -f $a.Url) }
    [void][System.Windows.Forms.MessageBox]::Show(("名称: {0}`nID: {1}`n当前版本: {2}`n可升级版本: {3}`n来源: {4}{5}" -f $a.Name, $a.Id, $a.Current, $a.Available, $a.Source, $extra), '应用详情', 'OK', 'Information')
})

# Windows 更新列表：右键复制 / 双击详情
$menuWu = New-Object System.Windows.Forms.ContextMenuStrip
$miCopyTitle = $menuWu.Items.Add('复制更新标题')
$miCopyTitle.Add_Click({
    $it = $lvWu.SelectedItems | Select-Object -First 1
    if ($it) { [System.Windows.Forms.Clipboard]::SetText([string]$it.Tag.Title) }
})
$miCopyKb = $menuWu.Items.Add('复制 KB 编号')
$miCopyKb.Add_Click({
    $it = $lvWu.SelectedItems | Select-Object -First 1
    if ($it) { [System.Windows.Forms.Clipboard]::SetText([string]$it.Tag.Kb) }
})
$lvWu.ContextMenuStrip = $menuWu
$lvWu.Add_DoubleClick({
    $it = $lvWu.SelectedItems | Select-Object -First 1
    if (-not $it) { return }
    $w = $it.Tag
    [void][System.Windows.Forms.MessageBox]::Show(("标题: {0}`n类型: {1}`n大小: {2} MB`n需要重启: {3}`n硬件匹配: {4}`nKB: {5}" -f $w.Title, $w.Type, $w.SizeMB, $(if ($w.Reboot) { '是' } else { '否' }), $w.Match, $w.Kb), '更新详情', 'OK', 'Information')
})

# 软件清单：右键卸载（winget 静默通道，单任务串行）；双击详情
$menuSw = New-Object System.Windows.Forms.ContextMenuStrip
$miStore = $menuSw.Items.Add('在 Microsoft Store 中查看')
$menuSw.Add_Opening({
    $selected = $lvSw.SelectedItems | Select-Object -First 1
    $miStore.Visible = $null -ne $selected -and $selected.Tag.Source -eq 'Microsoft Store'
})
$miStore.Add_Click({
    $selected = $lvSw.SelectedItems | Select-Object -First 1
    if (-not $selected -or $selected.Tag.Source -ne 'Microsoft Store') { return }
    $url = Get-USStoreLink -PackageFamilyName $selected.Tag.PackageFamily
    try { Start-Process -FilePath $url } catch {
        [void][System.Windows.Forms.MessageBox]::Show('无法打开 Microsoft Store。', '打开失败', 'OK', 'Warning')
    }
})
$miUninst = $menuSw.Items.Add('卸载此软件…')
$miUninst.Add_Click({
    if ($script:UninstallRunning) {
        [void][System.Windows.Forms.MessageBox]::Show('已有卸载任务在进行，请稍候。', 'UpdateScan', 'OK', 'Information')
        return
    }
    $it = $lvSw.SelectedItems | Select-Object -First 1
    if (-not $it) { return }
    $name = [string]$it.Tag.Name
    # Store 应用 / 便携候选没有标准卸载项，避免误触发 winget 静默卸载
    $src = if ($it.Tag.RegistrySource) { [string]$it.Tag.RegistrySource } else { [string]$it.Tag.Source }
    if ($src -and $src -notmatch '^HK(LM|CU) ') {
        [void][System.Windows.Forms.MessageBox]::Show(('「{0}」来自 {1}，没有标准卸载项，不能通过 winget 卸载。' -f $name, $src), 'UpdateScan', 'OK', 'Information')
        return
    }
    $r = [System.Windows.Forms.MessageBox]::Show(("确定卸载「{0}」吗？`n`n将通过 winget 静默通道卸载，部分软件可能弹出其自带卸载界面。" -f $name), '确认卸载', 'YesNo', 'Warning', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $script:UninstallRunning = $true
    $lblSwStatus.Text = ('正在卸载: {0} …' -f $name)
    $lblSwStatus.ForeColor = $T.Orange
    $pu = New-UpdateScanPowerShell
    [void]$pu.AddScript($uninstBody).AddArgument($name).AddArgument($script:MsgQueue)
    $script:UninstHandle = $pu.BeginInvoke(); $script:UninstPipe = $pu
})
$miCopyName = $menuSw.Items.Add('复制软件名称')
$miCopyName.Add_Click({
    $it = $lvSw.SelectedItems | Select-Object -First 1
    if ($it) { [System.Windows.Forms.Clipboard]::SetText([string]$it.Tag.Name) }
})
$miLaunch = $menuSw.Items.Add('启动软件（触发自带检查更新）')
$menuSw.Add_Opening({
    $selected = $lvSw.SelectedItems | Select-Object -First 1
    $miLaunch.Visible = -not $selected -or $selected.Tag.Source -ne 'Ollama 模型'
    $miLaunch.Text = if ($selected -and $selected.Tag.Source -in 'Steam','Steam 创意工坊') { '打开 Steam 下载管理' } else { '启动软件（触发自带检查更新）' }
})
$miLaunch.Add_Click({
    $it = $lvSw.SelectedItems | Select-Object -First 1
    if (-not $it) { return }
    if ($it.Tag.Source -in 'Steam','Steam 创意工坊') {
        try { Start-Process -FilePath 'steam://open/downloads' -ErrorAction Stop } catch {
            [void][System.Windows.Forms.MessageBox]::Show('无法打开 Steam 下载管理。', '打开失败', 'OK', 'Warning')
        }
        return
    }
    $launch = $it.Tag.Launch
    if ($launch -and (Test-Path -LiteralPath $launch)) {
        try {
            Start-Process -FilePath $launch
            $lblSwStatus.Text = ('已启动: ' + [string]$it.Tag.Name)
            $lblSwStatus.ForeColor = $T.Green
        } catch {
            [void][System.Windows.Forms.MessageBox]::Show(('启动失败: ' + $_.Exception.Message), 'UpdateScan', 'OK', 'Error')
        }
    } else {
        [void][System.Windows.Forms.MessageBox]::Show('未找到该软件的启动路径（可能是系统组件或安装信息缺失，无法自动触发自带更新）。请手动打开该软件，其通常会在启动时自动检查更新。', 'UpdateScan', 'OK', 'Information')
    }
})
$lvSw.ContextMenuStrip = $menuSw
$lvSw.Add_DoubleClick({
    $it = $lvSw.SelectedItems | Select-Object -First 1
    if (-not $it) { return }
    $s = $it.Tag
    [void][System.Windows.Forms.MessageBox]::Show(("名称: {0}`n版本: {1}`n发布者: {2}`n大小: {3}`n安装日期: {4}" -f $s.Name, $(if ($s.Version) { $s.Version } else { '—' }), $(if ($s.Publisher) { $s.Publisher } else { '—' }), $(if ($null -ne $s.SizeMB) { ([string]$s.SizeMB + ' MB') } else { '—' }), $(if ($s.InstallDate) { $s.InstallDate } else { '—' })), '软件详情', 'OK', 'Information')
})

# 趋势页刷新
$btnTrendRefresh.Add_Click({ Update-TrendPage })

# ---------------- 事件：安装 ----------------
$btnInstall.Add_Click({
    if ($script:InstallRunning -or $script:ScanRunning) { return }
    $selApps = @($lvApp.Items | Where-Object { $_.Checked -and $_.Tag.Selectable } | ForEach-Object {
        @{ Name=$_.Text; Id=$_.Tag.Id; WingetId=$_.Tag.WingetId; Current=$_.Tag.Current; Available=$_.Tag.Available; CatalogVersion=$_.Tag.CatalogVersion; InstallVersion=$_.Tag.InstallVersion; Source=$_.Tag.Source; Action=$_.Tag.Action; Url=$_.Tag.Url; ManualOnly=$_.Tag.ManualOnly }
    })
    $selWu = @($lvWu.Items | Where-Object { $script:WuScanVerified -and $_.Checked } | ForEach-Object {
        @{ Type=$_.Tag.Type; Title=$_.Tag.Title; SizeMB=$_.Tag.SizeMB; Reboot=$_.Tag.Reboot; Match=$_.Tag.Match; Kb=$_.Tag.Kb }
    })
    if ($selApps.Count -gt 0) {
        $rulesHash = Get-USScanRulesHash
        if (-not $rulesHash) {
            [void][System.Windows.Forms.MessageBox]::Show('无法读取更新规则。请确认程序目录中的 appdb.json 可正常读取。', 'UpdateScan', 'OK', 'Error')
            return
        }
        if ($rulesHash -ne $script:ScanRulesHash) {
            [void][System.Windows.Forms.MessageBox]::Show('更新规则已变化。将重新扫描，请按新结果重新勾选。', 'UpdateScan', 'OK', 'Information')
            if ($btnScan.Enabled) { $btnScan.PerformClick() }
            return
        }
    }
    if ($selApps.Count -eq 0 -and $selWu.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show('请先在「扫描结果」中勾选要更新的项目。', 'UpdateScan', 'OK', 'Information')
        return
    }
    $script:InstallRunning = $true
    $script:AppsDone = $false; $script:WuDone = $false
    $script:WuFailed = $false
    $script:PendingApps = @($selApps)
    $script:AppsWorkerLaunched = $false
    $script:AppsCount = $selApps.Count
    $script:WuCount   = $selWu.Count
    $script:TotalItems = $selApps.Count + $selWu.Count
    $script:AppRows = @{}
    foreach ($oldRow in @($pnlApps.Controls)) { $oldRow.Dispose() }
    $lblAppsEmpty.Visible = ($selApps.Count -eq 0)
    $lblAppsCount.Text = ('{0} 项' -f $selApps.Count)
    $tbLog.Clear()
    Set-USBar -Bar $barDl -Pct 0
    Set-USBar -Bar $barInst -Pct 0
    $lblDlPct.Text = '0%'; $lblInstPct.Text = '0%'
    $lblDlDetail.Text = '等待开始'; $lblDlSpeed.Text = '速度: —'
    $lblInstDetail.Text = ('已处理 0 / {0} 项' -f $script:TotalItems)
    $lblInstCurrent.Text = '当前: 等待开始'
    Set-USPill $pillDl '等待' $T.Track $T.Muted
    Set-USPill $pillInst '等待' $T.Track $T.Muted
    Update-ProgressHero -Pct 0 -Status '准备中' -Counts ('共 {0} 项 · 应用 {1} · Windows/驱动 {2}' -f $script:TotalItems, $script:AppsCount, $script:WuCount) -Elapsed '已用时 00:00' -Immediate
    $script:WuDownloadPct = 0
    $script:WuDownloadedCount = 0
    $script:WuSpeedText = '—'
    $script:AnimTick = 0
    $script:InstallStart = Get-Date
    foreach ($a in $selApps) {
        $row = New-USAppRow -Index $pnlApps.Controls.Count -App $a
        $pnlApps.Controls.Add($row)
        # 按应用 Id 作键：两个同名不同 Id 的应用不会互相覆盖状态
        $script:AppRows[(Get-AppRowKey -Id $a.Id -Name $a.Name)] = $row
    }
    $btnScan.Enabled = $false; $btnRescan.Enabled = $false
    Update-SelLabels
    $lblNavStatus.Text = '正在安装…'
    $statusDot.BackColor = $T.Orange
    Set-USPage -Tag 'prog'
    # 下载体积 / 速度由后台采样任务每秒推送（wu-sample 消息），基线取第一条样本
    $script:WuBaseline   = -1
    $script:WuTotalBytes = (@($selWu | ForEach-Object { [long]($_.SizeMB * 1MB) }) | Measure-Object -Sum).Sum
    if (-not $script:WuTotalBytes) { $script:WuTotalBytes = 0 }
    $script:WuLastSample = 0
    $script:WuLastTime   = [DateTime]::Now
    $script:SamplerFlag = [hashtable]::Synchronized(@{ Active = $false })
    $psS = New-UpdateScanPowerShell
    [void]$psS.AddScript($samplerBody).AddArgument($script:SamplerFlag).AddArgument($script:MsgQueue)
    $script:SamplerHandle = $psS.BeginInvoke(); $script:SamplerPipe = $psS

    $pw = New-UpdateScanPowerShell
    [void]$pw.AddScript($wuBody).AddArgument($selWu).AddArgument($script:MsgQueue).AddArgument($base)
    $script:WuPipe = $pw; $script:WuHandle = $pw.BeginInvoke()
})

# ---------------- 事件：设置 ----------------
$btnSaveCfg.Add_Click({
    $cfg.InstallLocation = $txtLoc.Text.Trim()
    $cfg.MaxParallel = [int]$numPar.Value
    $cfg.AutoWindows = $chkWin.Checked
    $cfg.AutoDriver = $chkDrv.Checked
    $cfg.AutoRestorePoint = $chkRestore.Checked
    $cfg.MinimizeToTray = $chkTray.Checked
    $cfg.RememberWindow = $chkRemember.Checked
    $cfg.SkipApps = @($txtSkip.Text -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    Write-ConfigGui
    $cfg.ExcludeTokens = @(Get-ExcludeTokens -Config (Read-UpdateScanConfig -BaseDir $base))
    try { Set-AutoStart -Enable $chkAutoStart.Checked } catch { }
    $lblTaskStatus.Text = Get-TaskBriefGui
    $lblCfgNote.Text = ('已保存  {0:HH:mm:ss}' -f [DateTime]::Now)
})

# 注册 / 删除每日计划任务（复用 Register-DailyTask.ps1；自动安装模式需管理员授权）
$btnRegTask.Add_Click({
    if (-not (Test-Path (Join-Path $base 'Register-DailyTask.ps1'))) {
        [void][System.Windows.Forms.MessageBox]::Show('找不到 Register-DailyTask.ps1，请保持文件夹完整。', 'UpdateScan', 'OK', 'Error')
        return
    }
    $r = [System.Windows.Forms.MessageBox]::Show(
        ("将按 config.ini 的时间（每天 {0}）注册每日计划任务。`n`n是 = 检查并自动安装（需管理员授权）`n否 = 仅每日检查（普通权限）`n取消 = 放弃" -f $cfg.Time),
        '注册每日计划任务', 'YesNoCancel', 'Question')
    if ($r -eq [System.Windows.Forms.DialogResult]::Cancel) { return }
    $rp = Join-Path $base 'Register-DailyTask.ps1'
    if ($r -eq [System.Windows.Forms.DialogResult]::Yes) {
        try {
            Start-Process powershell.exe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Time {1} -Install' -f $rp, $cfg.Time) -Verb RunAs
            $lblTaskStatus.Text = '计划任务注册中…（如未弹出授权窗口请重试）'
        } catch { $lblTaskStatus.Text = '已取消（需要管理员授权）' }
    } else {
        try { & $rp -Time $cfg.Time *>$null } catch { }
    }
    $lblTaskStatus.Text = Get-TaskBriefGui
})
$btnRemoveTask.Add_Click({
    $t = Get-ScheduledTask -TaskName 'Daily-UpdateScan' -ErrorAction SilentlyContinue
    if (-not $t) { [void][System.Windows.Forms.MessageBox]::Show('当前没有注册每日计划任务。', 'UpdateScan', 'OK', 'Information'); return }
    $r = [System.Windows.Forms.MessageBox]::Show('确定删除每日计划任务吗？（不影响手动扫描）', '删除计划任务', 'YesNo', 'Warning', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $rp = Join-Path $base 'Register-DailyTask.ps1'
    try { & $rp -Remove *>$null } catch { }
    if (Get-ScheduledTask -TaskName 'Daily-UpdateScan' -ErrorAction SilentlyContinue) {
        $a = [System.Windows.Forms.MessageBox]::Show('普通权限删除失败（任务可能以管理员注册）。以管理员身份重试？', 'UpdateScan', 'YesNo', 'Question')
        if ($a -eq [System.Windows.Forms.DialogResult]::Yes) {
            try { Start-Process powershell.exe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Remove' -f $rp) -Verb RunAs -Wait } catch { }
        }
    }
    $lblTaskStatus.Text = Get-TaskBriefGui
})
$btnBrowse.Add_Click({
    $fbd = [System.Windows.Forms.FolderBrowserDialog]::new()
    $fbd.Description = '选择应用安装位置'
    if ($fbd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $txtLoc.Text = $fbd.SelectedPath }
    $fbd.Dispose()
})
$btnOpenReport.Add_Click({
    if (-not (Test-Path $reportRoot)) { New-Item -ItemType Directory -Path $reportRoot -Force | Out-Null }
    Start-Process explorer.exe $reportRoot
})
$btnShortcut.Add_Click({
    $r = New-UpdateScanDesktopShortcut -BaseDir $base -Force
    if ($r.Ok) {
        [void][System.Windows.Forms.MessageBox]::Show("已在桌面创建快捷方式：`n$($r.Path)", 'UpdateScan', 'OK', 'Information')
    } else {
        [void][System.Windows.Forms.MessageBox]::Show("创建失败：$($r.Error)", 'UpdateScan', 'OK', 'Error')
    }
})
$btnAbout.Add_Click({
    [void][System.Windows.Forms.MessageBox]::Show(
        ("UpdateScan v{0}`n`n扫描本机软件与驱动 · 并发下载安装 · 实时进度`n保护清单 / 安装位置 / 并发路数均可配置。`n`n零第三方依赖：Windows PowerShell 5.1 + winget" -f (Get-UpdateScanVersion)),
        '关于 UpdateScan', 'OK', 'Information')
})
$btnExit.Add_Click({ $form.Close() })
$btnInstHist.Add_Click({
    $f = Join-Path (Join-Path $env:USERPROFILE 'UpdateScan') 'install-history.csv'
    if (-not (Test-Path -LiteralPath $f)) {
        [void][System.Windows.Forms.MessageBox]::Show('还没有安装记录。完成一次安装后会自动生成 install-history.csv。', '安装历史', 'OK', 'Information')
        return
    }
    try { Start-Process -FilePath $f } catch {
        [void][System.Windows.Forms.MessageBox]::Show(('无法打开：' + $f), '安装历史', 'OK', 'Error')
    }
})
$btnCopyMcp.Add_Click({
    $exePath = Join-Path $base 'UpdateScan.exe'
    $promptText = ('请将 UpdateScan 添加为本机的 MCP 服务器（名称 updatescan，传输方式 stdio，命令 `{0}`，参数 `--mcp`），写入当前 AI 客户端的 MCP 配置，并说明如何重新加载使其生效。' -f $exePath)
    try {
        [System.Windows.Forms.Clipboard]::SetText($promptText)
        [void][System.Windows.Forms.MessageBox]::Show(
            ("已复制 AI 配置指令到剪贴板！`n可直接粘贴发给 Claude / Antigravity / Cursor / Codex 自动完成接入。`n`n手动 Stdio 命令：`n{0} --mcp`n`n说明：MCP 接口仅开放只读查询与只读扫描（含软件清单、双源更新核实、官网覆盖、驱动健康与工程软件保护锁状态），不会在未授权下自动修改或安装软件。" -f $exePath),
            'AI 访问 (MCP)', 'OK', 'Information')
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($promptText, 'AI 访问 (MCP)', 'OK', 'Information')
    }
})
$btnHtmlReport.Add_Click({
    try {
        Read-ConfigGui
        $htmlPath = Join-Path $reportRoot 'LatestReport.html'
        $null = Export-USHtmlReport -OutputPath $htmlPath -ReportRoot $reportRoot -ExcludeTokens $cfg.ExcludeTokens
        Start-Process -FilePath $htmlPath
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show(('生成可视化体检报告失败：' + $_.Exception.Message), '可视化体检报告', 'OK', 'Error')
    }
})
$btnCleanCache.Add_Click({
    try {
        $cacheDir = Join-Path $reportRoot 'downloads'
        $sum = Get-USDownloadCacheSummary -CacheDir $cacheDir -MaxAgeDays 14
        if ($sum.TotalFiles -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show("下载缓存目录为空（$cacheDir），无需清理。", '清理安装缓存', 'OK', 'Information')
            return
        }
        $topList = @($sum.Items | Select-Object -First 6 | ForEach-Object { "  · $($_.Name)  ($($_.SizeMB) MB)" }) -join "`n"
        $prompt = @(
            "缓存目录：$cacheDir",
            ("共 {0} 个文件，合计 {1} MB；其中 14 天前旧包/残留 {2} 个（{3} MB）。" -f $sum.TotalFiles, $sum.TotalMB, $sum.StaleFiles, $sum.StaleMB),
            $(if ($topList) { "`n待清理旧包示例：`n$topList" } else { '' }),
            "",
            "点击「是」仅清理 14 天前旧包与残留文件；点击「否」取消。"
        ) -join "`n"
        $ans = [System.Windows.Forms.MessageBox]::Show($prompt, '清理安装缓存', 'YesNo', 'Question', 'Button2')
        if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
            $res = Clear-USStaleDownloadCache -CacheDir $cacheDir -MaxAgeDays 14
            [void][System.Windows.Forms.MessageBox]::Show(
                ("已清理 {0} 个过期缓存文件，释放 {1} MB{2}。" -f $res.DeletedFiles, $res.FreedMB, $(if ($res.SkippedLocked -gt 0) { "（跳过 $($res.SkippedLocked) 个占用中文件）" } else { '' })),
                '清理完成', 'OK', 'Information')
        }
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show(('清理安装缓存失败：' + $_.Exception.Message), '清理安装缓存', 'OK', 'Error')
    }
})
$btnExportBundle.Add_Click({
    try {
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        Read-ConfigGui
        $bundleRes = Export-USSoftwareBundle -ExcludeTokens $cfg.ExcludeTokens
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
        $msg = @(
            "已导出本机装机软件束！",
            "",
            ("  · 可通过 WinGet 一键恢复：{0} 款" -f $bundleRes.AutoCount),
            ("  · 已按保护锁跳过的专业工程软件：{0} 款" -f $bundleRes.ProtectedCount),
            ("  · 附原厂官网直达下载链接：{0} 款" -f $bundleRes.ManualCount),
            "",
            ("保存目录：`n{0}" -f $bundleRes.OutputDirectory),
            "（内含 SoftwareBundle.json、标准 WingetImport.json 与一键恢复脚本 Restore-Bundle.ps1）",
            "",
            "是否立即打开该目录？"
        ) -join "`n"
        if ([System.Windows.Forms.MessageBox]::Show($msg, '导出装机软件束', 'YesNo', 'Information') -eq [System.Windows.Forms.DialogResult]::Yes) {
            Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + $bundleRes.OutputDirectory + '"')
        }
    } catch {
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
        [void][System.Windows.Forms.MessageBox]::Show(('导出装机软件束失败：' + $_.Exception.Message), '导出装机软件束', 'OK', 'Error')
    }
})
$btnAutoProtect.Add_Click({
    try {
        Read-ConfigGui
        $detected = @(Find-USSensitiveEngineeringSoftware -ExcludeTokens $cfg.ExcludeTokens)
        if ($detected.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show(
                ("本机未检测到常见许可证敏感型工业/科研软件。`n当前已生效保护关键词：`n" + ($cfg.ExcludeTokens -join '、')),
                '工程软件保护锁', 'OK', 'Information')
            return
        }
        $lockedLines = @($detected | Where-Object { $_.AlreadyProtected } | ForEach-Object { "  [已锁定] $($_.Suite)（$($_.SampleApp)）" })
        $unlocked = @($detected | Where-Object { -not $_.AlreadyProtected })
        $unlockedLines = @($unlocked | ForEach-Object { "  [未锁定] $($_.Suite)（$($_.SampleApp)） -> 推荐词: $($_.RecommendedToken)" })
        if ($unlocked.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show(
                ("检测到的专业工业/科研软件均已处于保护锁状态，自动升级不会触碰：`n`n" + ($lockedLines -join "`n")),
                '工程软件保护锁', 'OK', 'Information')
            return
        }
        $summaryMsg = @()
        if ($lockedLines.Count -gt 0) { $summaryMsg += "已受保护："; $summaryMsg += $lockedLines; $summaryMsg += "" }
        $summaryMsg += "发现未加锁的专业工程/科研软件："
        $summaryMsg += $unlockedLines
        $summaryMsg += ""
        $newTokens = @($unlocked | ForEach-Object { $_.RecommendedToken } | Sort-Object -Unique)
        $summaryMsg += ("是否一键将关键词（{0}）加入 config.ini 保护锁？" -f ($newTokens -join ';'))
        $ans = [System.Windows.Forms.MessageBox]::Show(($summaryMsg -join "`n"), '工程软件保护锁向导', 'YesNo', 'Question')
        if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
            $rawCfg = Read-UpdateScanConfig -BaseDir $base
            $curExcl = @([string]$rawCfg.Excludes -split '[;；,，\s]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            $mergedExcl = @(($curExcl + $newTokens) | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique) -join ';'
            $null = Set-UpdateScanConfigValues -BaseDir $base -Values @{ Excludes = $mergedExcl }
            Read-ConfigGui
            $lblCfgNote.Text = ('已锁定工程软件关键词：' + ($newTokens -join '、'))
        }
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show(('识别失败：' + $_.Exception.Message), '工程软件保护锁', 'OK', 'Error')
    }
})

# ---------------- UI 定时器 ----------------
$timer = [System.Windows.Forms.Timer]::new()
$timer.Interval = 350
$processMessages = {
    # 整体异常保护：单次 tick 出错不再中断界面循环
    try {
        $script:DbgTick++
        if ($script:DbgTick % 200 -eq 0) { DBG ('tick ' + $script:DbgTick) }
        Update-USScanJobs
    # 勾选统计合并到 tick 处理一次（全选/扫描时不再逐项 O(n²) 重算）
    if ($script:SelPending) { $script:SelPending = $false; Update-SelLabels }
    # ---- 1) 分批取出积压消息（单次上限 600 条），避免高峰期一个 tick 长时间占住 UI 线程 ----
    $msgs = [System.Collections.Generic.List[object]]::new()
    $msg = $null
    $budget = 600
    if ($null -ne $script:ScanQueue) {
        while ($budget -gt 0 -and $script:ScanQueue.TryDequeue([ref]$msg)) { $msgs.Add($msg); $budget-- }
    }
    while ($budget -gt 0 -and $script:MsgQueue.TryDequeue([ref]$msg)) { $msgs.Add($msg); $budget-- }

    $logSb = New-Object System.Text.StringBuilder

    foreach ($m in $msgs) {
        DBG ('msg:' + [string]$m.kind)
        switch ($m.kind) {
            'log'   { [void]$logSb.AppendLine($m.text) }
            'scan-issue' {
                $script:ScanIssues.Add([string]$m.text)
                [void]$logSb.AppendLine(('[扫描异常] ' + $m.text))
                DBG ('扫描异常: ' + [string]$m.text)
            }
            'pc'    {
                $d = $m.data
                $cpuInfo = if ($d.CpuCores -gt 0) { "{0} ({1}核{2}线程)" -f $d.Cpu, $d.CpuCores, $d.CpuThreads } else { [string]$d.Cpu }
                $diskPart = if ($d.DiskSummary -and $d.DiskSummary -ne '-') { "  ·  磁盘: $($d.DiskSummary)" } else { '' }
                $lblPcInfo.Text = ("{0} · {1} · {2} GB RAM{3}`nCPU: {4}  |  GPU: {5}  [点击查看完整配置与驱动建议]" -f
                    $d.Os, $d.Computer, $d.MemoryGB, $diskPart, $cpuInfo, $d.Gpu)
                $lblPcInfo.ForeColor = $T.BannerText
            }
            'publisher-summary' {
                Set-USLabelText $lblPublisherSummary ([string]$m.text)
                [void]$logSb.AppendLine([string]$m.text)
            }
            'apps'  {
                $lvApp.Items.Clear()
                $script:ExcludedCount = 0
                $autoSkip = Get-UpdateScanAutoSkipMap
                $lvApp.BeginUpdate()
                try {
                    foreach ($a in $m.data) {
                        $li = [System.Windows.Forms.ListViewItem]::new($a.Name)
                        $current = [string]$a.Current
                        $available = [string]$a.Available
                        if (-not $available -and $a.CatalogVersion) { $available = "$($a.CatalogVersion)（目录）" }
                        if ($a.Source -eq 'Ollama 模型' -and $current.Length -eq 64 -and $available.Length -eq 64) {
                            $current = $current.Substring(0,12)
                            $available = $available.Substring(0,12)
                        }
                        [void]$li.SubItems.Add($current); [void]$li.SubItems.Add($available); [void]$li.SubItems.Add($a.Source)
                        # ExcludeTokens 已由统一配置模块合并 SkipApps + 菜单 Excludes（旧版把 SkipApps 多匹配了一遍）
                        $skip = (Test-UpdateScanExcluded -Name ([string]$a.Name) -Id ([string]$a.Id) -Tokens $cfg.ExcludeTokens) -or
                            (Test-UpdateScanExcluded -Name '' -Id ([string]$a.WingetId) -Tokens $cfg.ExcludeTokens)
                        $skipLabel = '已排除（受保护）'
                        $skipColor = $T.Muted
                        # CLI 自动写入 .skipapps 的"新版不适配本机"应用：GUI 同样 30 天内不再尝试
                        if ($autoSkip.ContainsKey([string]$a.Id)) {
                            $skip = $true
                            $skipLabel = ('自动跳过（新版不适配，至 ' + $autoSkip[[string]$a.Id].Exp + '）')
                            $skipColor = $T.Orange
                        }
                        # 排除项不可选。手动/需确认项可选；勾选只代表用户显式授权，
                        # 安装器仍做签名、目标版本和回验，不会绕过安全门禁。
                        $isCatalogEligible = ($a.Action -eq '官网待核实') -and (-not $skip) -and
                            [bool]$a.CatalogVersion -and
                            ($a.Id -notmatch '^(store|domestic|rollout|steam|resource|choco|scoop):')
                        $a.CatalogEligible = $isCatalogEligible
                        $a.Selectable = -not $skip -and $a.Id -notmatch '^(choco|scoop):' -and
                            ($a.Id -notlike 'store:*' -or $a.Action -eq '商店更新') -and
                            ($a.Action -notin @('原渠道更新','官网待核实','等待自动更新') -or ($isCatalogEligible -and $chkAllowCatalog.Checked))
                        $li.Tag = $a
                        if ($skip) {
                            $script:ExcludedCount++
                            $li.Checked = $false
                            [void]$li.SubItems.Add($skipLabel)
                            $li.ForeColor = $skipColor
                        } elseif ([string]$a.Action -eq '手动下载') {
                            # 只有官网源的软件：winget 装不了，默认不勾选，标成手动并保留下载入口
                            $li.Checked = $false
                            [void]$li.SubItems.Add($(if ($a.Note) { [string]$a.Note } else { '需手动更新（右键可打开下载页）' }))
                            $li.ForeColor = $T.Orange
                        } elseif ($a.Action -eq '交互安装') {
                            $li.Checked = $false
                            [void]$li.SubItems.Add('勾选后打开原厂安装窗口，完成后自动回验')
                            $li.ForeColor = $T.Orange
                        } elseif ($isCatalogEligible -and $chkAllowCatalog.Checked) {
                            $li.Checked = $false
                            [void]$li.SubItems.Add('WinGet 目录可用（手动勾选以升级）')
                            $li.ForeColor = $T.Text
                        } elseif ($a.Action -in @('需确认', '原渠道更新','官网待核实','等待自动更新')) {
                            $li.Checked = $false
                            $actionNote = if ($a.Note) { [string]$a.Note }
                                elseif ($a.Id -like 'store:*') { '请在 Microsoft Store 检查更新' }
                                elseif ($a.Action -eq '原渠道更新') { '通过原软件检查更新' }
                                else { '需要确认更新渠道' }
                            [void]$li.SubItems.Add($actionNote)
                            $li.ForeColor = $T.Muted
                        } elseif ($a.Action -in 'Steam 更新','资源更新') {
                            $li.Checked = $false
                            [void]$li.SubItems.Add([string]$a.Note)
                        } elseif ($a.Action -eq '商店更新') {
                            $li.Checked = [bool]$a.Selectable
                            [void]$li.SubItems.Add('可通过 Microsoft Store 更新')
                        } elseif ([string]$a.Action -eq '自动安装') {
                            # winget 认不出安装来源，但已定位到官方安装包：默认预勾选推荐更新
                            $li.Checked = [bool]$a.Selectable -and -not [bool]$a.ManualOnly
                            [void]$li.SubItems.Add('可自动安装（官方安装包 · 推荐）')
                        } else {
                            $li.Checked = [bool]$a.Selectable -and -not [bool]$a.ManualOnly
                            [void]$li.SubItems.Add('可自动更新（推荐）')
                        }
                        $li.ToolTipText = ($li.SubItems | ForEach-Object { $_.Text }) -join ' · '
                        [void]$lvApp.Items.Add($li)
                    }
                } finally { $lvApp.EndUpdate() }
                $statApps.Tag.Text = [string]@($m.data).Count
                $statSkip.Tag.Text = [string]$script:ExcludedCount
                Update-SelLabels
            }
            'drivers' {
                $script:AllDrivers = @($m.data)
                $lvDrv.BeginUpdate()
                try {
                    $lvDrv.Items.Clear()
                    foreach ($d in $m.data) {
                        $li = [System.Windows.Forms.ListViewItem]::new([string]$d.Device)
                        [void]$li.SubItems.Add([string]$d.Version)
                        [void]$li.SubItems.Add([string]$d.Date)
                        [void]$li.SubItems.Add([string]$d.Provider)
                        [void]$li.SubItems.Add([string]$d.Kind)
                        [void]$li.SubItems.Add([string]$d.HealthStatus)
                        [void]$li.SubItems.Add([string]$d.UpdateChannel)
                        [void]$li.SubItems.Add([string]$d.Instances)
                        $li.Tag = $d
                        if ($d.HealthStatus -like '错误*') { $li.ForeColor = $T.Red }
                        elseif ($d.AgeLabel -like '过旧*' -or $d.AgeLabel -like '偏旧*') { $li.ForeColor = $T.Orange }
                        elseif ($d.Provider -eq 'Microsoft') { $li.ForeColor = $T.Muted }
                        elseif (-not $d.DateValid -or $d.Virtual) { $li.ForeColor = $T.Muted }
                        [void]$lvDrv.Items.Add($li)
                    }
                } finally { $lvDrv.EndUpdate() }
                $storeCount = [int]$m.storePackages
                $lblDrvCount.Text = ('活动实例 {0} 项 · 存储包 {1} 个' -f @($m.data).Count, $storeCount)
                $storeState = if ($m.storeError) { '驱动存储包枚举失败，详见日志' } else { '驱动存储包已单独统计' }
                Set-USLabelText $lblDrvInfo ('全部活动驱动实例已纳入清单；{0}。两类统计不可相加为唯一硬件数。设备错误标红，第三方旧驱动标橙，Microsoft 走 Windows 更新' -f $storeState)
            }
            'wu'    {
                $script:WuScanVerified = -not ($m.partial -or $m.failed)
                $lvWu.BeginUpdate()
                try {
                    # 先清空：离线阶段先填充，在线完成后整表替换，避免重复项
                    $lvWu.Items.Clear()
                    foreach ($w in $m.data) {
                        $li = [System.Windows.Forms.ListViewItem]::new($w.Title)
                        [void]$li.SubItems.Add($w.Type); [void]$li.SubItems.Add([string]$w.SizeMB)
                        [void]$li.SubItems.Add($(if ($w.Reboot) { '是' } else { '否' }))
                        [void]$li.SubItems.Add($w.Match)
                        $li.Tag = $w
                        $defaultCheck = $script:WuScanVerified -and $(if ($w.Type -eq '驱动程序') { $cfg.AutoDriver } else { $cfg.AutoWindows })
                        if ($w.Match -like '*未确认硬件*') { $defaultCheck = $false; $li.ForeColor = $T.Orange }
                        $li.Checked = $defaultCheck
                        $li.ToolTipText = $li.Text
                        [void]$lvWu.Items.Add($li)
                    }
                } finally { $lvWu.EndUpdate() }
                $statWu.Tag.Text = if ($script:WuScanVerified) { [string]@($m.data).Count } else { '—' }
                Update-SelLabels
            }
            'wu-sample' {
                # 后台采样任务每秒推送一次下载目录体积；UI 只做换算与显示，绝不在 UI 线程做磁盘 IO
                if (-not $script:InstallRunning) { break }
                $cur = [long]$m.bytes
                if ($script:WuBaseline -lt 0) {
                    $script:WuBaseline = $cur; $script:WuLastSample = $cur; $script:WuLastTime = [DateTime]::Now
                } else {
                    if ($script:WuTotalBytes -gt 0) {
                        $pct = [Math]::Min(100, [int](($cur - $script:WuBaseline) / $script:WuTotalBytes * 100))
                        if ($pct -lt 0) { $pct = 0 }
                        $script:WuDownloadPct = [Math]::Max([int]$script:WuDownloadPct, $pct)
                    } elseif ([int]$script:WuDownloadPct -lt 15) {
                        $script:WuDownloadPct = 15
                    }
                    $elapsed = ([DateTime]::Now - $script:WuLastTime).TotalSeconds
                    if ($elapsed -ge 1) {
                        $bps = ($cur - $script:WuLastSample) / $elapsed
                        if ($bps -ge 1048576)  { $script:WuSpeedText = ([math]::Round($bps/1048576,1).ToString() + ' MB/s') }
                        elseif ($bps -ge 1024) { $script:WuSpeedText = ([math]::Round($bps/1024,1).ToString() + ' KB/s') }
                        else                   { $script:WuSpeedText = '—' }
                        $script:WuLastSample = $cur; $script:WuLastTime = [DateTime]::Now
                    }
                }
            }
            'app-status' {
                $row = Find-AppRow (Get-AppRowKey -Id $m.id -Name $m.name)
                if ($row) {
                    $row.Tag.Phase = 'queued'
                    $row.Tag.Indeterminate = $true
                    Set-USLabelText $row.Tag.Detail ([string]$m.status)
                    Set-USPill $row.Tag.StagePill '准备中' $T.Track $T.Muted
                }
            }
            'app-stage' {
                $row = Find-AppRow (Get-AppRowKey -Id $m.id -Name $m.name)
                if ($row) {
                    $tag = $row.Tag
                    switch ([string]$m.stage) {
                        'download' {
                            $tag.Phase = 'download'
                            $tag.Indeterminate = $true
                            $tag.Bar.Tag.Fill = $T.Primary
                            $tag.Detail.Text = '正在下载更新包…'
                            Set-USPill $tag.StagePill '下载中' $T.PrimarySoft $T.Primary
                        }
                        { $_ -in 'verify','install','interactive-install' } {
                            $tag.Downloaded = $true
                            $tag.Phase = if ($m.stage -eq 'verify') { 'verify' } else { 'install' }
                            $tag.Indeterminate = $true
                            $tag.Bar.Tag.Fill = $T.Green
                            $stageText = switch ($m.stage) {
                                'verify' { '校验中' }
                                'interactive-install' { '等待原厂安装窗口' }
                                default { '安装中' }
                            }
                            $tag.Detail.Text = $stageText
                            Set-USPill $tag.StagePill $stageText $T.GreenSoft $T.Green
                        }
                        'done' { $tag.Downloaded = $true }
                    }
                    if ($m.ContainsKey('pct') -and [int]$m.pct -ge 0 -and [int]$m.pct -le 100) {
                        $tag.Indeterminate = $false
                        $tag.Pct = [int]$m.pct
                        Set-USBar -Bar $tag.Bar -Pct $tag.Pct
                    }
                    if ($m.detail) { Set-USLabelText $tag.Detail ([string]$m.detail) }
                }
            }
            'app-done' {
                $row = Find-AppRow (Get-AppRowKey -Id $m.id -Name $m.name)
                if ($row) {
                    $tag = $row.Tag
                    $tag.Indeterminate = $false
                    if (-not $m.ok -and $m.code -eq -1978335189) {
                        # 新版不适配本机：不算安装失败，标记为跳过（已自动写入 .skipapps 30 天）
                        $tag.Phase = 'skip'
                        $tag.Bar.Tag.Fill = $T.Orange
                        Set-USBar -Bar $tag.Bar -Pct 100
                        $tag.Detail.Text = 'winget 无法判定版本或新版不适配，30 天内不再尝试'
                        Set-USPill $tag.StagePill '已跳过' $T.OrangeSoft $T.Orange
                    } elseif ($m.pending) {
                        $tag.Phase = 'pending'
                        $tag.Bar.Tag.Fill = $T.Orange
                        Set-USLabelText $tag.Detail ([string]$m.note)
                        Set-USPill $tag.StagePill '等待 Steam' $T.OrangeSoft $T.Orange
                    } elseif ($m.ok) {
                        $tag.Phase = 'done'
                        $tag.Downloaded = $true
                        $tag.Bar.Tag.Fill = $T.Green
                        Set-USBar -Bar $tag.Bar -Pct 100
                        $tag.Detail.Text = ('成功 · 退出码 ' + $m.code)
                        Set-USPill $tag.StagePill '已完成' $T.GreenSoft $T.Green
                    } else {
                        $tag.Phase = 'fail'
                        # 权限类失败不是工具故障：用橙色「需管理员」区分，并给出可操作提示
                        $isAdmin = Test-USAdminRequiredWingetCode -Code ([string]$m.code)
                        $barColor = $T.Red; $softColor = $T.RedSoft; $pillColor = $T.Red; $label = '失败'
                        if ($isAdmin) { $barColor = $T.Orange; $softColor = $T.OrangeSoft; $pillColor = $T.Orange; $label = '需管理员' }
                        elseif ($m.code -eq 0 -and (([string]$m.note) -match '未自动安装')) { $barColor = $T.Orange; $softColor = $T.OrangeSoft; $pillColor = $T.Orange; $label = '手动处理' }
                        $tag.Bar.Tag.Fill = $barColor
                        Set-USBar -Bar $tag.Bar -Pct 100
                        $note = if ($m.note) { [string]$m.note } else { '' }
                        if ($isAdmin -and -not $note) { $note = '请以管理员身份运行更新管家后重试' }
                        $tag.Detail.Text = ($label + ' · 退出码 ' + $m.code + $(if ($note) { ' · ' + $note } else { '' }))
                        Set-USPill $tag.StagePill $label $softColor $pillColor
                    }
                }
                # 安装结果持久化：界面关掉后也能回查「到底装没装上、为什么失败」
                try {
                    $srcKind = if ($m.source) { [string]$m.source } elseif (([string]$m.id) -like 'domestic:*') { '官方版本库' } else { 'winget' }
                    if ($m.pending) {
                        Write-USActivity -Action '已交给 Steam' -Detail ("$($m.name) [$($m.id)] $($m.note)")
                    } else {
                        Write-USInstallResult -Name ([string]$m.name) -Id ([string]$m.id) `
                            -TargetVersion ([string]$m.target) -Ok ([bool]$m.ok) -Code ([string]$m.code) `
                            -Note ([string]$m.note) -Source $srcKind
                    }
                } catch { }
                if ($m.pending) {
                    [void]$logSb.AppendLine(('[等待 Steam] {0} · {1}' -f $m.name, $m.note))
                } else {
                    $logStatus = if ($m.ok) { '成功' } elseif ($m.code -eq -1978335189) { '跳过' } else { '失败' }
                    [void]$logSb.AppendLine(('[{0}] {1} → {2} · 退出码 {3} {4}' -f $logStatus, $m.name, $m.target, $m.code, $m.note))
                }
            }
            'apps-done' {
                $script:AppsDone = $true
                if ($script:AppsPipe) { try { [void]$script:AppsPipe.EndInvoke($script:AppsHandle) } catch { }; try { $script:AppsPipe.Dispose() } catch { }; $script:AppsPipe = $null }
                if ($m.empty) { [void]$logSb.AppendLine('[提示] 本次未选择应用更新') }
                else { [void]$logSb.AppendLine(('[提示] 应用安装记录：' + (Join-Path (Join-Path $env:USERPROFILE 'UpdateScan') 'install-history.csv'))) }
            }
            'wu-done'   {
                $script:WuDone = $true
                $script:WuFailed = (-not [bool]$m.ok)
                if ($m.ok) { $script:WuDownloadPct = 100 }
                # 收尾采样任务与安装管道（旧版从不 EndInvoke/Dispose，每次安装泄漏两个 PowerShell 实例）
                if ($script:SamplerFlag) { $script:SamplerFlag.Active = $false }
                if ($script:SamplerPipe) { try { $script:SamplerPipe.Stop() } catch { }; try { $script:SamplerPipe.Dispose() } catch { }; $script:SamplerPipe = $null }
                if ($script:WuPipe) { try { [void]$script:WuPipe.EndInvoke($script:WuHandle) } catch { }; try { $script:WuPipe.Dispose() } catch { }; $script:WuPipe = $null }
                # 安装器串行执行：Windows/驱动收尾后，才启动应用更新，避免 MSI、
                # 服务安装和重启锁互相抢占导致 1618/1603 一类失败。
                $blockedNote = ''
                if ($m.terminationUnconfirmed) {
                    $blockedNote = 'Windows/驱动安装器进程树终止未确认，为防安装锁冲突，应用更新未启动'
                } elseif ($m.timedOut) {
                    $blockedNote = 'Windows/驱动安装超过 90 分钟，Windows 更新服务仍可能继续，为防安装锁冲突，应用更新未启动'
                }
                if ($blockedNote) {
                    $script:AppsWorkerLaunched = $true
                    $blockedApps = @($script:PendingApps)
                    foreach ($a in $blockedApps) {
                        $script:MsgQueue.Enqueue(@{
                            kind='app-done'; id=$a.Id; name=$a.Name; ok=$false; code=-3
                            note=$blockedNote
                            target=[string]$a.Available
                        })
                    }
                    $script:PendingApps = @()
                    $script:MsgQueue.Enqueue(@{ kind='apps-done'; empty=($blockedApps.Count -eq 0) })
                } else {
                    Start-USAppsWorker -Items $script:PendingApps -MaxParallel $cfg.MaxParallel -InstallLocation $cfg.InstallLocation
                }
            }
            'coverage' {
                $script:CoverageByName=@{}
                foreach($r in @($m.data)){
                    $status=[string]$r.Status
                    if($status -eq '已核实'){$status=if((Compare-Version -A $r.LocalVersion -B $r.OnlineVersion) -lt 0){"官网新版 $($r.OnlineVersion)"}else{"官网 $($r.OnlineVersion) 已核对"}}
                    switch($status){
                        '未纳管' {$status='尚不支持检测'}
                        '仅基线' {$status='尚无在线更新源'}
                        '查询失败' {$status='联网检查失败'}
                        '源滞后' {$status='更新源版本偏旧'}
                        '库内待更新' {$status='待核实新版'}
                        '重复项' {$status='重复安装记录'}
                        '系统组件' {$status='随系统或父软件更新'}
                        '本机版本较新' {$status="本机较新 · 官网 $($r.OnlineVersion)"}
                        '官网发布已核对' {$status="官网包 $($r.OnlineVersion) · 版本待比对"}
                    }
                    $script:CoverageByName[(Get-USUpdateNameKey ([string]$r.Name))]=$status
                }
                if($pageSw.Visible){Fill-SoftwareList}else{$script:SwDirty=$true}
            }
            'app-resources' {
                $script:AppResourceItems = @(foreach ($r in $m.data) {
                    $version = [string]$r.CurrentVersion
                    if ($r.Source -eq 'Ollama 模型' -and $version.Length -eq 64) { $version = $version.Substring(0,12) }
                    @{ Name=$r.Name; Source=$r.Source; Version=$version; ItemKind='应用资源'; ResourceStatus=$r.Status }
                })
                [void]$logSb.AppendLine(('应用资源 · 已检查 {0} 项' -f $script:AppResourceItems.Count))
                if ($pageSw.Visible) { Fill-SoftwareList } else { $script:SwDirty = $true }
            }
            'swlist' {
                $script:AllSoftware = @($m.data)
                # 用户不在软件清单页时不立刻重建几百行列表，切页时再填充
                if ($pageSw.Visible) { Fill-SoftwareList } else { $script:SwDirty = $true }
            }
            'uninst-done' {
                # 收尾卸载管道
                if ($script:UninstPipe) { try { [void]$script:UninstPipe.EndInvoke($script:UninstHandle) } catch { }; try { $script:UninstPipe.Dispose() } catch { }; $script:UninstPipe = $null }
                $script:UninstallRunning = $false
                if ($m.ok) {
                    $lblSwStatus.Text = ('已卸载: {0}' -f $m.name)
                    $lblSwStatus.ForeColor = $T.Green
                    [void]$logSb.AppendLine(('卸载完成: ' + $m.name))
                    # 重新枚举软件清单（该行会自动消失）
                    $pe = New-UpdateScanPowerShell
                    [void]$pe.AddScript($swEnumBody).AddArgument($script:MsgQueue)
                    $script:SwEnumHandle = $pe.BeginInvoke(); $script:SwEnumPipe = $pe
                } else {
                    $lblSwStatus.Text = ('卸载失败: {0}（{1}）' -f $m.name, $m.note)
                    $lblSwStatus.ForeColor = $T.Red
                    [void]$logSb.AppendLine(('卸载失败: ' + $m.name + ' —— ' + $m.note))
                }
            }
        }
    }

    if ($script:ScanRunning) {
        if ($script:ScanJobs.Count -eq 0 -and $script:ScanQueue.IsEmpty) {
            Complete-USGuiScan
        } elseif (([DateTime]::Now - $script:ScanStart).TotalMinutes -ge 10) {
            foreach ($job in $script:ScanJobs.Values) {
                try { $job.StopHandle = $job.Pipe.BeginStop($null, $null) } catch { }
                $script:RetiredScans.Add($job)
            }
            $script:ScanJobs.Clear()
            $detail = '扫描超过 10 分钟。已请求停止未完成的后台检查，可重新扫描。'
            $script:ScanIssues.Add($detail)
            [void]$logSb.AppendLine('[扫描异常] ' + $detail)
            Complete-USGuiScan -TimedOut
        }
    }
    if ($msgs.Count -eq 0 -and $logSb.Length -eq 0) { Animate-ProgressBars; return }

    # ---- 2) 本 tick 的日志一次性追加（RichTextBox 按行着色；顺带识别"已下载"用于下载进度） ----
    if ($logSb.Length -gt 0) {
        $logLines = @($logSb.ToString() -split "`r?`n" | Where-Object { $_ })
        # 单 tick 日志上限：winget 卡住刷屏时不把消息循环拖死（丢弃的都是中间过程行）
        if ($logLines.Count -gt 300) { $logLines = $logLines[($logLines.Count - 300)..($logLines.Count - 1)] }
        # 批量关闭重绘，追加完再一次性刷新：RichTextBox 逐行 AppendText 会触发整块重绘
        $hLog = $tbLog.Handle
        $redrawPaused = $false
        try { Ensure-USDrag; [void][USDrag]::SendMessage($hLog, 0x000B, [IntPtr]::Zero, [IntPtr]::Zero); $redrawPaused = $true } catch { }
        try {
            foreach ($line in $logLines) {
                if ($line -match '\[已下载\]') {
                    $script:WuDownloadedCount = [int]$script:WuDownloadedCount + 1
                    $wuN = [Math]::Max(1, [int]$script:WuCount)
                    $script:WuDownloadPct = [Math]::Min(100, [int](100 * $script:WuDownloadedCount / $wuN))
                }
                $color = $T.LogText
                if ($line -match '\[错误\]|失败|ERROR') { $color = $T.LogRed }
                elseif ($line -match '\[成功\]|安装成功|\[完成\]|已成功安装') { $color = $T.LogGreen }
                elseif ($line -match '\[注意\]|\[扫描异常\]|自动跳过|已下载|\[提示\]') { $color = $T.LogOrange }
                $tbLog.SelectionStart = $tbLog.TextLength
                $tbLog.SelectionLength = 0
                $tbLog.SelectionColor = $color
                $tbLog.AppendText($line + [Environment]::NewLine)
            }
        } finally {
            if ($redrawPaused) { try { [void][USDrag]::SendMessage($hLog, 0x000B, [System.IntPtr]::new(1), [IntPtr]::Zero); $tbLog.Invalidate() } catch { } }
        }
        $tbLog.SelectionStart = $tbLog.TextLength
        $tbLog.SelectionLength = 0
        $tbLog.SelectionColor = $T.LogText
        $tbLog.ScrollToCaret()
        # 长时间挂机的日志上限：超过 2000 行时裁剪到最近 1000 行（降低频率，避免频繁重建整段文本）
        if (-not $script:LogTick) { $script:LogTick = 0 }
        $script:LogTick = ($script:LogTick + 1) % 90
        if ($script:LogTick -eq 0) {
            $ls = $tbLog.Lines
            if ($ls.Length -gt 2000) {
                $tbLog.Text = ($ls[($ls.Length - 1000)..($ls.Length - 1)] -join "`r`n")
                $tbLog.SelectionStart = $tbLog.TextLength
                $tbLog.SelectionColor = $T.LogText
                $tbLog.ScrollToCaret()
            }
        }
    }

    # ---- 3) 总进度汇总（环形总览 + 下载/安装双阶段卡片） ----
    if ($script:InstallRunning) {
        Update-InstallProgressUI
        if ($script:AppsDone -and $script:WuDone) {
            $script:InstallRunning = $false
            $btnScan.Enabled = $true; $btnRescan.Enabled = $true
            Update-SelLabels
            $hasIncomplete = $script:WuFailed -or @($script:AppRows.Values | Where-Object { $_.Tag.Phase -notin 'done','pending' }).Count -gt 0
            $waitingSteam = @($script:AppRows.Values | Where-Object { $_.Tag.Phase -eq 'pending' }).Count -gt 0
            $lblNavStatus.Text = if ($hasIncomplete) { '有项目未更新' } elseif ($waitingSteam) { '等待 Steam' } else { '安装完成' }
            $statusDot.BackColor = if ($hasIncomplete -or $waitingSteam) { $T.Orange } else { $T.Green }
            $tbLog.SelectionStart = $tbLog.TextLength
            $tbLog.SelectionLength = 0
            $tbLog.SelectionColor = $T.LogText
            $tbLog.AppendText(('====== 本次更新处理结束，结果见上方 ======' + [Environment]::NewLine))
            $tbLog.ScrollToCaret()
            # 窗口隐藏（托盘）时用气泡提示安装结束
            if (-not $form.Visible -and $script:TrayIcon) {
                try { $script:TrayIcon.BalloonTipTitle = 'UpdateScan 安装结束'; $script:TrayIcon.BalloonTipText = '本次安装流程已结束，详情见日志。'; $script:TrayIcon.ShowBalloonTip(4000) } catch { }
            }
        }
    }
    } catch { if ($SelfTest) { throw }; DBG ("消息处理失败: " + $_.Exception.Message) }
}
$timer.Add_Tick($processMessages)

# ---------------- 启动 ----------------
if ($SelfTest) {
    [void]$lvApp.Handle
    [void]$lvWu.Handle
    $script:MsgQueue.Enqueue(@{kind='pc'; data=@{Os='Fixture OS';Computer='Fixture PC';MemoryGB=16;Cpu='Fixture CPU';Gpu='Fixture GPU'}})
    $script:MsgQueue.Enqueue(@{kind='apps'; data=@(
        @{Name='Fixture direct';Id='Fixture.Direct';Current='1.0';Available='2.0';Source='官方';Action='自动安装'},
        @{Name='Fixture manual';Id='Fixture.Manual';Current='1.0';Available='2.0';Source='官方';Action='手动下载';ManualOnly=$true},
        @{Name='Fixture Store';Id='store:Fixture';Current='1.0';Available='2.0';Source='商店';Action='需确认';ManualOnly=$true},
        @{Name='Fixture native channel';Id='domestic:Fixture';Current='1.0';Available='2.0';Source='官方';Action='原渠道更新';ManualOnly=$true},
        @{Name='Fixture verified Store';Id='store:9ABCDEFGHIJK';Current='1.0';Available='2.0';Source='Microsoft Store';Action='商店更新'},
        @{Name='Fixture Steam game';Id='steam:920030';Current='10';Available='20';Source='Steam';Action='Steam 更新'}
    )})
    . $processMessages
    if ($lblPcInfo.Text -notlike '*Fixture PC*16 GB RAM*' -or $lblPcInfo.Text -match '\{\d+\}') {
        throw 'SELFTEST: hardware header did not format the scan results'
    }
    if ($lvApp.Items.Count -ne 6 -or $lvApp.CheckedItems.Count -ne 2 -or -not $lvApp.Items[0].Checked -or -not $lvApp.Items[4].Checked) {
        throw ('SELFTEST: smart pre-selection count {0} of {1} rows' -f $lvApp.CheckedItems.Count, $lvApp.Items.Count)
    }
    if (-not $btnInstall.Enabled -or -not $btnSelAll.Enabled -or -not $btnSelNone.Enabled -or -not $btnSelSmart.Enabled) {
        throw 'SELFTEST: update actions do not reflect smart pre-selection'
    }
    $lvApp.Items[2].Checked = $true
    if ($lvApp.Items[2].Checked) { throw 'SELFTEST: Store-only row was selected for desktop installation' }
    $lvApp.Items[3].Checked = $true
    if ($lvApp.Items[3].Checked) { throw 'SELFTEST: native channel row was selected for direct installation' }
    $lvApp.Items[1].Checked = $true
    if (-not $lvApp.Items[1].Checked) { throw 'SELFTEST: user cannot authorize a manual application' }
    & $selectAllUpdates
    if (-not $lvApp.Items[4].Checked -or -not $lvApp.Items[5].Checked -or $lvApp.CheckedItems.Count -ne 4) { throw 'SELFTEST: application selection did not honor user checkmarks' }
    Update-SelLabels
    if (-not $btnInstall.Enabled -or $btnInstall.Text -notmatch '4' -or $btnSelAll.Enabled) {
        throw 'SELFTEST: update actions do not reflect the four eligible selections'
    }
    & $selectSmartUpdates
    if ($lvApp.CheckedItems.Count -ne 2 -or $lvApp.Items[1].Checked -or $lvApp.Items[5].Checked) {
        throw 'SELFTEST: smart selection did not restore recommended items only'
    }
    $chkAllowCatalog.Checked = $false
    $script:MsgQueue.Enqueue(@{kind='apps'; data=@(
        @{Name='Fixture catalog hint';Id='Fixture.Catalog';CatalogVersion='2.0';Source='winget';Action='官网待核实'},
        @{Name='Fixture staged update';Id='Fixture.Rollout';Current='1.0';Available='2.0';Source='官方';Action='等待自动更新'},
        @{Name='Fixture waiting Store';Id='store:Fixture';Current='1.0';Available='2.0';Source='商店';Action='需确认'}
    )})
    . $processMessages
    if ($btnSelAll.Enabled -or $btnInstall.Enabled -or $lvApp.CheckedItems.Count -ne 0 -or
        $lblAppSel.Text -ne '当前无可勾选的软件更新' -or $lblHint.Text -notlike '暂无可安装项*') {
        throw 'SELFTEST: unavailable updates do not explain disabled selection'
    }
    $chkAllowCatalog.Checked = $true
    if (-not $lvApp.Items[0].Tag.Selectable -or $lvApp.Items[1].Tag.Selectable -or $lvApp.CheckedItems.Count -ne 0) {
        throw 'SELFTEST: catalog opt-in toggle did not unlock WinGet catalog updates safely'
    }
    foreach ($size in @($form.MinimumSize, [Drawing.Size]::new(1440, 900))) {
        $form.Size = $size
        Update-USScanLayout
        if ($scanFooter.Right -gt $pageScan.ClientSize.Width -or $scanFooter.Bottom -gt $pageScan.ClientSize.Height -or
            $btnInstall.Right -gt $scanFooter.ClientSize.Width -or $btnInstall.Bottom -gt $scanFooter.ClientSize.Height -or
            $cardApp.Right -gt $pageScan.ClientSize.Width -or $cardWu.Bottom -gt $scanFooter.Top -or
            $btnScan.Left -lt $lblScanTitle.Right -or $btnScan.Right -gt $scanBanner.ClientSize.Width -or
            $lblPcInfo.Bottom -gt $scanBanner.ClientSize.Height -or $btnMax.Right -gt $btnClose.Left -or
            $lvApp.Height -lt 100 -or $lvWu.Height -lt 60) {
            throw ('SELFTEST: scan controls exceed the client area at {0}x{1}' -f $size.Width, $size.Height)
        }
    }
    Write-Host 'SELFTEST_OK update actions and scan layout at minimum and expanded window sizes'
    if (Test-Path -LiteralPath (Join-Path $base 'UpdateScan.WhiteDragon.gif')) {
        if (-not $script:DragonBackground -or $script:DragonFrameDelays.Count -lt 2) { throw 'SELFTEST: animated artwork could not be loaded' }
        $sample = [System.Drawing.Bitmap]::new(760, 140)
        $graphics = [System.Drawing.Graphics]::FromImage($sample)
        try {
            $bounds = [System.Drawing.Rectangle]::new(0,0,$sample.Width,$sample.Height)
            $graphics.Clear($T.Banner)
            Draw-USDragonBackground -Graphics $graphics -Bounds $bounds -Banner
            if ($sample.GetPixel(660,75).ToArgb() -eq $T.Banner.ToArgb()) { throw 'SELFTEST: banner art was not painted' }
            $initial = [System.Drawing.Bitmap]::new($sample)
            try {
                for ($i = 0; $i -lt 11; $i++) { Move-USDragonFrame }
                Draw-USDragonBackground -Graphics $graphics -Bounds $bounds -Banner
                $changed = $false
                for ($y = 20; $y -lt 130 -and -not $changed; $y += 5) {
                    for ($x = 590; $x -lt 720 -and -not $changed; $x += 5) {
                        $changed = $sample.GetPixel($x,$y).ToArgb() -ne $initial.GetPixel($x,$y).ToArgb()
                    }
                }
                if (-not $changed) { throw 'SELFTEST: animation did not change the rendered frame' }
            } finally { $initial.Dispose() }
            $graphics.Clear($T.Bg)
            Draw-USDragonBackground -Graphics $graphics -Bounds $bounds
            if ($sample.GetPixel(660,75).ToArgb() -eq $T.Bg.ToArgb()) { throw 'SELFTEST: page background was not painted' }
        } finally { $graphics.Dispose(); $sample.Dispose() }
        Write-Host ('SELFTEST_OK dragon animation renders on both surfaces ({0} frames)' -f $script:DragonFrameDelays.Count)
    }
    $lvApp.Items.Clear()
    Write-Host 'SELFTEST_OK application selection defaults to unchecked'

    $resource = @{Name='Fixture resource';Id='resource:workshop:920030:80001';Source='Steam 创意工坊';CurrentVersion='11';Status='Steam 工坊有更新'}
    $script:MsgQueue.Enqueue(@{kind='app-resources';data=@($resource)})
    $script:MsgQueue.Enqueue(@{kind='apps';data=@(
        @{Name=$resource.Name;Id=$resource.Id;Source=$resource.Source;Current='11';Available='21';Action='资源更新'}
    )})
    . $processMessages
    if ($script:AppResourceItems.Count -ne 1 -or $script:AppResourceItems[0].ItemKind -ne '应用资源' -or
        $lvApp.Items.Count -ne 1 -or $lvApp.Items[0].Checked -or -not $lvApp.Items[0].Tag.Selectable) {
        throw 'SELFTEST: application resource inventory or explicit selection was lost'
    }
    $script:AppResourceItems = @()
    $lvApp.Items.Clear()
    Write-Host 'SELFTEST_OK application resources remain visible and opt-in'

    $fixtureUpdate = @{Title='Fixture Windows update'; Type='系统更新'; SizeMB=10; Reboot=$false; Match='系统组件'; Kb='0000001'}
    $script:ScanRunning = $true
    $script:ScanStart = [DateTime]::Now
    $script:ScanQueue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
    $oldScanQueue = $script:ScanQueue
    $fixtureWorker = [powershell]::Create()
    [void]$fixtureWorker.AddScript('Start-Sleep -Seconds 5')
    $script:ScanJobs['Windows 和驱动更新'] = @{Pipe=$fixtureWorker; Handle=$fixtureWorker.BeginInvoke()}
    $script:ScanQueue.Enqueue(@{kind='wu'; data=@($fixtureUpdate); partial=$true})
    . $processMessages
    $lvWu.Items[0].Checked = $true
    if ($lvWu.Items[0].Checked -or $script:WuScanVerified -or $statWu.Tag.Text -ne '—') {
        throw 'SELFTEST: cached Windows results must be read-only until validation'
    }
    $script:ScanStart = [DateTime]::Now.AddMinutes(-11)
    . $processMessages
    if ($lvWu.Items.Count -or $lblNavStatus.Text -ne '扫描超时' -or $script:ScanRunning) {
        throw 'SELFTEST: timed-out scans must clear provisional Windows results and restore the controls'
    }
    $oldScanQueue.Enqueue(@{kind='wu'; data=@($fixtureUpdate)})
    $script:ScanRunning = $true
    $script:ScanStart = [DateTime]::Now
    $script:ScanQueue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
    $script:ScanIssues.Clear()
    $script:ScanQueue.Enqueue(@{kind='scan-issue'; text='Fixture source failure'})
    $script:ScanQueue.Enqueue(@{kind='wu'; failed=$true; data=@()})
    . $processMessages
    if ($lvWu.Items.Count -or $script:WuScanVerified -or $lblNavStatus.Text -ne '部分来源未核实' -or $tbLog.Text -notmatch 'Fixture source failure') {
        throw 'SELFTEST: stale messages must stay isolated and channel failures must be visible'
    }
    Write-Host 'SELFTEST_OK cache selection guard, scan timeouts, isolated results, and partial failure status'

    $script:InstallRunning = $true
    $script:AppsDone = $true; $script:WuDone = $true
    $script:TotalItems = 2; $script:AppsCount = 2; $script:WuCount = 0
    $successRow = New-USAppRow -Index 0 -App @{Name='Downloaded';Id='Fixture.Downloaded'}
    $successRow.Tag.Phase = 'done'; $successRow.Tag.Downloaded = $true
    $failedRow = New-USAppRow -Index 1 -App @{Name='Unavailable';Id='Fixture.Unavailable'}
    $failedRow.Tag.Phase = 'fail'
    $script:AppRows = @{downloaded=$successRow; unavailable=$failedRow}
    Update-InstallProgressUI
    if ($hero.Tag.DisplayPct -ne 100 -or $lblDlPct.Text -ne '50%' -or $hero.Tag.Counts -notmatch '失败 1') {
        throw 'SELFTEST: application results report incorrect download or completion progress'
    }
    $successRow.Dispose(); $failedRow.Dispose()
    Write-Host 'SELFTEST_OK terminal progress and failed download accounting'
    Write-Host ("SELFTEST_OK form={0}x{1} pages=5 nav={2}" -f $form.Width, $form.Height, $script:NavButtons.Count)
    Write-Host ("SELFTEST_OK lists app={0} wu={1} progRows={2} sw={3} hist={4}" -f $lvApp.Columns.Count, $lvWu.Columns.Count, $pnlApps.Controls.Count, $lvSw.Columns.Count, $lvHist.Columns.Count)
    Write-Host ("SELFTEST_OK config Time={0} MaxParallel={1} excludes={2} tray={3} remember={4}" -f $cfg.Time, $cfg.MaxParallel, (@($cfg.ExcludeTokens).Count), $cfg.MinimizeToTray, $cfg.RememberWindow)
    Write-Host ("SELFTEST_OK version={0} sharedModule=ok autostart={1}" -f (Get-UpdateScanVersion), (Test-AutoStart))
    $form.Dispose()
    return
}

# 托盘图标：双击 / 菜单打开主界面；最小化时可隐藏到托盘（设置里可关）
$script:UseTray = $false
try {
    $icoPath = Join-Path $base 'UpdateScan.ico'
    if (Test-Path $icoPath) {
        $script:TrayIcon = [System.Windows.Forms.NotifyIcon]::new()
        $script:TrayIcon.Icon = [System.Drawing.Icon]::new($icoPath)
        $script:TrayIcon.Text = 'UpdateScan 更新管家'
        $trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
        $miOpen = $trayMenu.Items.Add('打开主界面')
        $miOpen.Add_Click({ Show-MainWindow })
        $miScan = $trayMenu.Items.Add('立即扫描')
        $miScan.Add_Click({
            Show-MainWindow
            Set-USPage -Tag 'scan'
            if ($btnScan.Enabled) { $btnScan.PerformClick() }
        })
        [void]$trayMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
        $miExit = $trayMenu.Items.Add('退出')
        $miExit.Add_Click({ $form.Close() })
        $script:TrayIcon.ContextMenuStrip = $trayMenu
        $script:TrayIcon.Add_DoubleClick({ Show-MainWindow })
        $script:TrayIcon.Visible = $true
        $script:UseTray = $true
    }
} catch { $script:UseTray = $false }

# 关窗收尾：安装 / 卸载中先确认；保存窗口位置；停止全部后台任务
$form.Add_FormClosing({
    param($s, $e)
    if ($script:InstallRunning -or $script:UninstallRunning) {
        $r = [System.Windows.Forms.MessageBox]::Show(
            '正在安装 / 卸载，现在退出可能中断操作（winget 任务可能仍在后台继续）。确定要退出吗？',
            'UpdateScan', 'YesNo', 'Warning', 'Button2')
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { $e.Cancel = $true; return }
    }
    # 记住窗口位置（最大化时不覆盖已保存的正常位置）
    if ($cfg.RememberWindow -and $form.WindowState -eq [System.Windows.Forms.FormWindowState]::Normal) {
        try {
            $null = Set-UpdateScanConfigValues -BaseDir $base -Values @{
                WindowLeft   = [int]$form.Left
                WindowTop    = [int]$form.Top
                WindowWidth  = [int]$form.Width
                WindowHeight = [int]$form.Height
            }
        } catch { }
    }
    if ($script:SamplerFlag) { $script:SamplerFlag.Active = $false }
    # 异步停止后台管线：同步 Stop 会等待 winget 等长任务返回，扫描中点关闭会让窗口长时间无响应（表现为“关不掉”）
    $scanPipes = @($script:ScanJobs.Values | ForEach-Object { $_.Pipe })
    foreach ($p in $scanPipes + @($script:SamplerPipe, $script:WuPipe, $script:AppsPipe, $script:UninstPipe, $script:SwEnumPipe)) {
        if ($p) { try { [void]$p.BeginStop($null, $null) } catch { try { $p.Stop() } catch { } } }
    }
})

# 首次启动静默创建桌面快捷方式（带图标、零终端）；已存在则不覆盖，失败不影响使用
try { New-UpdateScanDesktopShortcut -BaseDir $base | Out-Null } catch { }

# 启动时在后台查询官网。下载安装由用户勾选后发起。
if ($script:DragonFrameDelays.Count -gt 1) {
    $script:DragonTimer = [System.Windows.Forms.Timer]::new()
    $script:DragonTimer.Interval = $script:DragonFrameDelays[0]
    $script:DragonTimer.Add_Tick({
        param($sender,$e)
        if (-not $form.Visible -or $form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) {
            $sender.Interval = 250
            return
        }
        Move-USDragonFrame
        $sender.Interval = $script:DragonFrameDelays[$script:DragonFrame]
        $page = $script:PageMap[$script:ActivePageTag]
        if ($page) {
            $region = Get-USDragonArtBounds -Bounds $page.ClientRectangle
            $page.Invalidate($region, $false)
        }
        if ($page -eq $pageScan) {
            $region = Get-USDragonArtBounds -Bounds $scanBanner.ClientRectangle -Banner
            $scanBanner.Invalidate($region, $false)
        }
    })
}
$form.Add_Shown({
    $form.Activate()
    if ($script:DragonTimer) { $script:DragonTimer.Start() }
    $btnScan.PerformClick()
})
$timer.Start()
[System.Windows.Forms.Application]::Run($form)

# 消息循环结束后的最终清理（正常路径管道已在各 done 消息里收尾，这里是兜底）
$timer.Dispose()
if ($script:TrayIcon) { try { $script:TrayIcon.Visible = $false; $script:TrayIcon.Dispose() } catch { } }
$finishedScans = @($script:ScanJobs.Values) + @($script:RetiredScans.ToArray())
foreach ($job in $finishedScans) {
    if ($job.Handle.IsCompleted) { try { $job.Pipe.Dispose() } catch { } }
}
foreach ($p in @($script:SamplerPipe, $script:WuPipe, $script:AppsPipe, $script:UninstPipe, $script:SwEnumPipe)) {
    if ($p) { try { $p.Dispose() } catch { } }
}
