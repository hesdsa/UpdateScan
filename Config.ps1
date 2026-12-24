#Requires -Version 5.1
<#
.SYNOPSIS
    UpdateScan 统一配置读写模块（Menu.ps1 / Check-Updates.ps1 / UpdateScanGUI.ps1 共用）。
.DESCRIPTION
    解决的问题：过去三处各自读写 config.ini，字段集合不同、保存时整体覆盖，
    导致在图形界面点一次「保存设置」就把命令行版的 Excludes（Zemax / CAD 等工程软件保护清单）
    和 KeepDays 抹掉；反之在菜单改时间，图形界面的设置也会丢失。

    本模块保证：
      1) 读取时认识全部已知键，未知键也原样保留（兼容旧配置与未来扩展）
      2) 保存时输出全部键 + 说明注释，绝不丢字段
      3) 所有写操作都是「先读完整配置 -> 只改本次要改的键 -> 整体保存」
      4) Excludes（关键词，CLI）与 SkipApps（应用 ID，GUI）合并成同一份排除集，
         两条路径设置的「永不更新」在扫描与自动升级时都生效
      5) 保存为原子替换（临时文件 + Replace）：进程中途崩溃 / 断电不会留下半写的
         config.ini；跨进程用命名 Mutex 保护读-改-写，避免 GUI 与菜单并发保存时
         后写者覆盖先写者的修改

    调用方式：. (Join-Path $base 'Config.ps1')   # dot-source
    本文件需保存为 UTF-8 with BOM（Windows PowerShell 5.1 要求）。
#>

$script:USConfigOrder = @(
    'Time', 'Excludes', 'SkipApps', 'KeepDays', 'MaxParallel',
    'InstallLocation', 'AutoWindows', 'AutoDriver', 'MinimizeToTray', 'RememberWindow',
    'JunkMinAgeHours', 'AutoRestorePoint', 'WuMaxAutoDownloadMB', 'AllowCatalogSelect'
)

$script:USConfigDefaults = [ordered]@{
    Time             = '10:00'
    Excludes         = 'zemax;autodesk;autocad;cad'
    SkipApps         = ''
    KeepDays         = '30'
    MaxParallel      = '4'
    InstallLocation  = ''
    AutoWindows      = 'false'
    AutoDriver       = 'false'
    MinimizeToTray   = 'true'
    RememberWindow   = 'true'
    JunkMinAgeHours  = '24'
    AutoRestorePoint = 'true'
    WuMaxAutoDownloadMB = '2048'
    AllowCatalogSelect = 'true'
}

$script:USConfigHelp = @(
    '# UpdateScan 配置文件（由工具自动维护，手工编辑亦可；请勿改键名）',
    '# Time            = 每日计划任务运行时间（24 小时制 HH:mm）',
    '# Excludes        = 不更新的软件关键词，分号分隔，名称或包 ID 包含即排除（命令行引擎 / 菜单）',
    '# SkipApps        = 永不更新的应用 ID，逗号分隔（图形界面）',
    '# KeepDays        = 报告保留天数（超期自动清理）',
    '# MaxParallel     = winget 并发升级路数（1-8）',
    '# InstallLocation = 应用安装位置（图形界面，留空=使用默认）',
    '# AutoWindows     = 图形界面扫描后默认勾选系统更新（true/false）',
    '# AutoDriver      = 图形界面扫描后默认勾选驱动更新（true/false）',
    '# MinimizeToTray  = 图形界面最小化到托盘（true/false）',
    '# RememberWindow  = 图形界面记住窗口位置与大小（true/false）',
    '# JunkMinAgeHours = 垃圾清理保护窗：只清理修改时间早于 N 小时的文件（防止误删正在使用的文件）',
    '# AutoRestorePoint = 自动安装更新前创建系统还原点（true/false；需管理员与系统还原开启）',
    '# WuMaxAutoDownloadMB = 命令行每日任务中单个 Windows 更新允许自动下载的最大体积（MB，0=不限制）。',
    '#                    超过的更新只写进报告不自动下载（大版本更新常有数 GB，会把扫描拖上几十分钟；界面手动勾选安装不受此限）',
    '# AllowCatalogSelect = 图形界面允许手动勾选「官网待核实」的 WinGet 目录更新（true/false；仍不自动预勾选）'
)

function Test-UpdateScanProtectedInstallDir {
    param([string]$Dir)
    if ([string]::IsNullOrWhiteSpace($Dir)) { return $false }
    $full = try { [System.IO.Path]::GetFullPath($Dir).TrimEnd('\') } catch { $Dir.TrimEnd('\') }
    foreach ($sysDir in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432)) {
        if (-not [string]::IsNullOrWhiteSpace($sysDir)) {
            $pf = $sysDir.TrimEnd('\')
            if ($full.Equals($pf, [System.StringComparison]::OrdinalIgnoreCase) -or
                $full.StartsWith($pf + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }
    }
    if ($full -match '(?i)\\WindowsApps(\\|$)') { return $true }
    return $false
}

function Test-UpdateScanDirectoryWritable {
    param([string]$Dir)
    if ([string]::IsNullOrWhiteSpace($Dir) -or -not (Test-Path -LiteralPath $Dir -PathType Container)) { return $false }
    if (Test-UpdateScanProtectedInstallDir -Dir $Dir) { return $false }
    $probe = Join-Path $Dir ('.us_write_' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [System.IO.File]::WriteAllText($probe, '', [System.Text.Encoding]::ASCII)
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        return $true
    } catch {
        return $false
    }
}

function Get-UpdateScanDataDir {
    <# 双模式数据目录：便携目录可写时原位读写（100% 兼容便携版）；
       部署在 Program Files / WindowsApps 或只读目录时自动路由到 %LOCALAPPDATA%\UpdateScan #>
    param([string]$BaseDir)
    if (-not $BaseDir) {
        $BaseDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
    }
    if (Test-UpdateScanDirectoryWritable -Dir $BaseDir) {
        return $BaseDir
    }
    $appDataRoot = if ($env:UPDATESCAN_APPDATA_DIR) { $env:UPDATESCAN_APPDATA_DIR }
                   elseif ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'UpdateScan' }
                   else { Join-Path $env:USERPROFILE 'UpdateScan' }
    if (-not (Test-Path -LiteralPath $appDataRoot)) {
        try { New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null } catch { }
    }
    return $appDataRoot
}

function Get-UpdateScanConfigPath {
    param([string]$BaseDir)
    if (-not $BaseDir) {
        $BaseDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
    }
    $dataDir = Get-UpdateScanDataDir -BaseDir $BaseDir
    return (Join-Path $dataDir 'config.ini')
}

function Read-UpdateScanConfig {
    param([string]$BaseDir)
    if (-not $BaseDir) {
        $BaseDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
    }
    $cfg = [ordered]@{}
    foreach ($k in $script:USConfigOrder) { $cfg[$k] = $script:USConfigDefaults[$k] }
    $path = Get-UpdateScanConfigPath -BaseDir $BaseDir
    # 标准安装模式下首次启动：若用户数据目录尚无 config.ini，先继承安装目录自带的默认模板 config.ini
    $seedPath = Join-Path $BaseDir 'config.ini'
    $readFrom = if (Test-Path -LiteralPath $path) { $path }
                elseif ((Test-Path -LiteralPath $seedPath) -and ($seedPath -ne $path)) { $seedPath }
                else { $null }
    if ($readFrom) {
        foreach ($line in (Get-Content -LiteralPath $readFrom -Encoding UTF8)) {
            $s = $line -replace '^\uFEFF', ''      # 兼容带 BOM 的首行
            if ($s -match '^\s*([A-Za-z][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$') {
                $cfg[$Matches[1]] = $Matches[2]    # 已知键覆盖，未知键保留
            }
        }
    }
    return $cfg
}

function Save-UpdateScanConfig {
    param([string]$BaseDir, [System.Collections.IDictionary]$Config)
    $path  = Get-UpdateScanConfigPath -BaseDir $BaseDir
    $lines = @($script:USConfigHelp)
    foreach ($k in $script:USConfigOrder) {
        $v = if ($Config.Contains($k) -and $null -ne $Config[$k]) { [string]$Config[$k] }
             else { [string]$script:USConfigDefaults[$k] }
        $lines += ('{0}={1}' -f $k, $v)
    }
    # 未来新增 / 手工写入的键也一并保留，绝不丢失
    foreach ($k in @($Config.Keys)) {
        if ($script:USConfigOrder -notcontains $k) {
            $lines += ('{0}={1}' -f $k, [string]$Config[$k])
        }
    }

    # 原子替换 + 命名 Mutex：防止 GUI / 菜单 / 引擎并发保存时互相覆盖，或崩溃留下半写文件。
    # 用同卷改名（Move-Item -Force）实现原子替换——不依赖 File.Replace，
    # 因为 .NET 4.8.1（Win11 24H2）已移除 System.NullString，无法给备份参数传真 null。
    $mutex = $null
    $locked = $false
    try {
        $mutex = New-Object System.Threading.Mutex($false, 'Local\UpdateScanConfig')
        try { $locked = $mutex.WaitOne(5000) } catch { $locked = $false }
        $text = (($lines -join "`r`n") + "`r`n")
        $tmp  = "$path.tmp"
        [System.IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding $true))
        $moved = $false; $lastErr = $null
        for ($attempt = 0; $attempt -lt 3 -and -not $moved; $attempt++) {
            try {
                Move-Item -Path $tmp -Destination $path -Force -ErrorAction Stop
                $moved = $true
            } catch {
                $lastErr = $_
                Start-Sleep -Milliseconds 200
            }
        }
        if (-not $moved) { throw $lastErr }
    } catch {
        throw ("保存配置失败（文件可能被其它程序占用）: {0}" -f $_.Exception.Message)
    } finally {
        Remove-Item "$path.tmp" -Force -ErrorAction SilentlyContinue
        if ($locked) { try { $mutex.ReleaseMutex() } catch { } }
        if ($mutex)  { $mutex.Dispose() }
    }
}

function Set-UpdateScanConfigValues {
    <# 只修改传入的键，其余键（含其他脚本负责的字段）原样保留 #>
    param([string]$BaseDir, [hashtable]$Values)
    $cfg = Read-UpdateScanConfig -BaseDir $BaseDir
    foreach ($k in $Values.Keys) { $cfg[$k] = $Values[$k] }
    Save-UpdateScanConfig -BaseDir $BaseDir -Config $cfg
    return $cfg
}

function Get-ExcludeTokens {
    <# 把 Excludes 关键词与 SkipApps 应用 ID 合并、去重，供扫描与自动升级共用 #>
    param([System.Collections.IDictionary]$Config)
    $tokens = @()
    foreach ($src in @($Config['Excludes'], $Config['SkipApps'])) {
        if ($src) {
            $tokens += @([string]$src -split '[;；,，\s]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
    }
    return @($tokens | Sort-Object -Unique)
}
