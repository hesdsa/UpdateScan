#Requires -Version 5.1
# UpdateScan 子模块 4/4：本机硬件配置、PC 助手性能/内存/网络调优、启动项管理、垃圾清理与强制删除
# ---------------- 本机配置 ----------------
function Get-PcConfig {
    $os     = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $cpu    = Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
    # 显卡改走注册表枚举（毫秒级）：本机 Oray/ToDesk/MuMu 等虚拟显示驱动会把
    # Win32_VideoController 的 WMI 查询拖到 15 秒以上，是整机扫描慢的头号原因（实测 32s → 1.5s）。
    $gpuCls = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
    $gpus   = @(Get-ChildItem $gpuCls -ErrorAction SilentlyContinue | ForEach-Object {
        $d = (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).DriverDesc
        if ($d -and $d -notmatch 'Microsoft|Basic Display|Virtual|OrayIdd|Todesk|GameViewer|MuMu|Parsec|Sunlogin') { [string]$d }
    })
    $board  = Get-CimInstance Win32_BaseBoard -ErrorAction SilentlyContinue | Select-Object -First 1
    $memGB  = if ($os) { [math]::Round($os.TotalVisibleMemorySize / 1MB, 1) } else { 0 }
    $diskParts = @()
    try {
        foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
            if ($d.DriveType -eq [System.IO.DriveType]::Fixed -and $d.IsReady) {
                $totGB = [math]::Round($d.TotalSize / 1GB, 0)
                $freeGB = [math]::Round($d.AvailableFreeSpace / 1GB, 0)
                $diskParts += ('{0} {1}/{2}GB可用' -f $d.Name.TrimEnd('\'), $freeGB, $totGB)
            }
        }
    } catch { }
    [pscustomobject]@{
        Computer       = $env:COMPUTERNAME
        Os             = if ($os) { ($os.Caption + ' ' + $os.OSArchitecture).Trim() } else { '-' }
        Build          = if ($os) { $os.Version } else { '-' }
        Cpu            = if ($cpu) { $cpu.Name.Trim() } else { '-' }
        CpuCores       = if ($cpu -and $cpu.NumberOfCores) { [int]$cpu.NumberOfCores } else { 0 }
        CpuThreads     = if ($cpu -and $cpu.NumberOfLogicalProcessors) { [int]$cpu.NumberOfLogicalProcessors } else { 0 }
        Gpu            = if ($gpus.Count) { ($gpus -join '; ') } else { '-' }
        Board          = if ($board) { (($board.Manufacturer + ' ' + $board.Product).Trim()) } else { '-' }
        MemoryGB       = $memGB
        DiskSummary    = if ($diskParts.Count) { ($diskParts -join ' | ') } else { '-' }
        PresentVendors = @((Get-PresentVendors) | ForEach-Object { $_ } | Where-Object { $_ })
    }
}

# ---------------- 文件夹大小（快速 .NET 枚举） ----------------
function Read-FolderSizeBytes {
    <# 用 .NET 枚举替代 Get-ChildItem -Recurse：给后台线程采样下载目录用。
       出错（目录不存在 / 文件被锁）返回 -1，调用方自行忽略。#>
    param([string]$Path)
    if (-not $Path -or -not (Test-Path $Path)) { return -1 }
    $size = [long]0
    try {
        $enum = [System.IO.Directory]::EnumerateFiles($Path, '*', [System.IO.SearchOption]::AllDirectories)
        foreach ($f in $enum) {
            try { $size += ([System.IO.FileInfo]::new($f)).Length } catch { }
        }
        return $size
    } catch {
        # 枚举中途抛异常（访问拒绝等）也返回已累计的部分，调用方按增量使用
        if ($size -gt 0) { return $size }
        return -1
    }
}

# ---------------- 桌面快捷方式 ----------------
function New-UpdateScanDesktopShortcut {
    <# 创建指向 wscript + 启动器 VBS 的桌面快捷方式。返回 @{ Ok; Path; Existed; Error }。
       默认创建 UpdateScan 主程序快捷方式；-ShortcutName / -VbsName / -Description 可为系列内
       其它工具（如 PC 助手）创建各自的快捷方式。已存在不覆盖；-Force 覆盖。#>
    param(
        [string]$BaseDir,
        [switch]$Force,
        [string]$ShortcutName = 'UpdateScan',
        [string]$VbsName = 'UpdateScan.vbs',
        [string]$Description = 'UpdateScan 软件与驱动更新管家（图形界面）',
        [string]$IconName = 'UpdateScan.ico'
    )
    $r = @{ Ok = $false; Path = ''; Existed = $false; Error = '' }
    try {
        $vbs = Join-Path $BaseDir $VbsName
        if (-not (Test-Path $vbs)) { $r.Error = ('找不到无窗口启动器: ' + $vbs); return $r }
        $lnkPath = Join-Path ([Environment]::GetFolderPath('Desktop')) ($ShortcutName + '.lnk')
        $r.Path = $lnkPath
        if ((Test-Path $lnkPath) -and -not $Force) { $r.Ok = $true; $r.Existed = $true; return $r }
        $ws  = New-Object -ComObject WScript.Shell
        $lnk = $ws.CreateShortcut($lnkPath)
        $lnk.TargetPath       = Join-Path $env:SystemRoot 'System32\wscript.exe'
        $lnk.Arguments        = '"' + $vbs + '"'
        $nativeHost = Join-Path $BaseDir 'UpdateScan.exe'
        if($VbsName -eq 'UpdateScan.vbs' -and (Test-Path -LiteralPath $nativeHost)){
            $lnk.TargetPath=$nativeHost
            $lnk.Arguments=''
        }
        $lnk.WorkingDirectory = $BaseDir
        $lnk.Description       = $Description
        $ico = Join-Path $BaseDir $IconName
        if (Test-Path $ico) { $lnk.IconLocation = ($ico + ',0') }
        $lnk.Save()
        $r.Ok = $true
    } catch {
        $r.Error = $_.Exception.Message
    }
    return $r
}

# ---------------- 性能加速（游戏模式 / GameDVR / GPU 硬件加速 / 电源计划） ----------------
function Get-PerfItems {
    <# 读取性能优化项的当前状态。返回行数组：@{ Id; Name; Admin; State; Suggest; Desc } #>
    $rows = @()
    $gm = $null
    try { $gm = (Get-ItemProperty 'HKCU:\Software\Microsoft\GameBar' -ErrorAction SilentlyContinue).AutoGameModeEnabled } catch { }
    $rows += @{
        Id = 'gamemode'; Name = 'Windows 游戏模式'; Admin = $false
        State = $(if ($gm -eq 1) { '已开启' } elseif ($gm -eq 0) { '已关闭' } else { '系统默认（新版 Windows 默认开启）' })
        Suggest = '开启'
        Desc = '游戏时优先分配 CPU / GPU 资源，暂停部分后台活动'
    }
    $dvr = $null
    try { $dvr = (Get-ItemProperty 'HKCU:\System\GameConfigStore' -ErrorAction SilentlyContinue).GameDVR_Enabled } catch { }
    $cap = $null
    try { $cap = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' -ErrorAction SilentlyContinue).AppCaptureEnabled } catch { }
    $dvrOn = if ($null -ne $dvr) { $dvr -eq 1 } elseif ($null -ne $cap) { $cap -eq 1 } else { $true }
    $rows += @{
        Id = 'gamedvr'; Name = '禁用 Xbox 后台录制 (Game DVR)'; Admin = $false
        State = $(if ($dvrOn) { '后台录制开启中' } else { '已禁用' })
        Suggest = '禁用'
        Desc = '关闭游戏后台录屏，释放 CPU 与磁盘开销（不影响手动截图 / 录制）'
    }
    $hags = $null
    try { $hags = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -ErrorAction SilentlyContinue).HwSchMode } catch { }
    $rows += @{
        Id = 'hags'; Name = '硬件加速 GPU 计划'; Admin = $true
        State = $(if ($hags -eq 2) { '已开启' } elseif ($hags -eq 1) { '已关闭' } else { '系统默认' })
        Suggest = '开启（重启后生效）'
        Desc = '把 GPU 调度交给显卡硬件处理，降低输入延迟（Win10 2004+ 与较新显卡支持）'
    }
    $planName = ''
    try {
        $out = (& powercfg.exe /getactivescheme 2>$null) -join ' '
        if ($out -match '\(([^\)]+)\)\s*$') { $planName = $Matches[1] }
    } catch { }
    $rows += @{
        Id = 'powerplan'; Name = '高性能电源计划'; Admin = $true
        State = $(if ($planName) { '当前: ' + $planName } else { '未知' })
        Suggest = '高性能（游戏 / 重负载）'
        Desc = '避免 CPU 降频；笔记本使用电池时功耗会增加'
    }
    $bga = $null
    try { $bga = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications' -ErrorAction SilentlyContinue).GlobalUserDisabled } catch { }
    $rows += @{
        Id = 'bgapps'; Name = '禁用后台应用'; Admin = $false
        State = $(if ($bga -eq 1) { '已禁用' } else { '已启用（系统默认）' })
        Suggest = '禁用（游戏 / 追求性能时）'
        Desc = '禁止 Microsoft Store 应用在后台运行，减少 CPU / 内存 / 网络占用（参考 winutil 做法）'
    }
    $sr = $null; $nti = $null; $gp = $null
    try { $sr = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' -ErrorAction SilentlyContinue).SystemResponsiveness } catch { }
    try { $nti = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' -ErrorAction SilentlyContinue).NetworkThrottlingIndex } catch { }
    try { $gp = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games' -ErrorAction SilentlyContinue).Priority } catch { }
    $mmcssOn = ($sr -eq 0 -and $nti -eq 4294967295 -and $gp -eq 6)
    $rows += @{
        Id = 'mmcss'; Name = '游戏调度优化 (MMCSS)'; Admin = $true
        State = $(if ($mmcssOn) { '已优化' } else { '系统默认' })
        Suggest = '优化（边际收益，完全可逆）'
        Desc = '游戏时暂停后台多媒体节流（SystemResponsiveness=0、关闭网络节流、提高 Games 任务优先级）'
    }
    $rows += @{
        Id = 'ultimateplan'; Name = '卓越性能电源计划'; Admin = $true
        State = $(if ($planName -match '卓越|Ultimate') { '已启用' } else { '未启用（当前: ' + $planName + '）' })
        Suggest = '台式机 / 游戏主机可选'
        Desc = '微软隐藏的 Ultimate Performance 计划（winutil 同款，powercfg 复制启用）；笔记本不建议，恢复默认切回平衡'
    }
    $vfx = $null
    try { $vfx = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualFXSetting' -ErrorAction SilentlyContinue).VisualFXSetting } catch { }
    $rows += @{
        Id = 'visualeffects'; Name = '视觉效果最佳性能'; Admin = $false
        State = $(if ($vfx -eq 2) { '已设置' } elseif ($vfx -eq 3) { '自定义' } else { '系统默认' })
        Suggest = '游戏 / 低配机可选'
        Desc = '关闭透明、动画等视觉效果（需注销或重启后生效；恢复默认 = 让 Windows 选择）'
    }
    $ms = $null
    try { $ms = (Get-ItemProperty 'HKCU:\Control Panel\Mouse' -ErrorAction SilentlyContinue).MouseSpeed } catch { }
    $rows += @{
        Id = 'mouseaccel'; Name = '关闭鼠标加速（增强指针精确度）'; Admin = $false
        State = $(if ($ms -eq 0) { '已关闭（FPS 推荐）' } else { '系统默认（开启）' })
        Suggest = '关闭（FPS 瞄准更稳）'
        Desc = '禁用 Windows 指针加速，鼠标位移与准星 1:1 对应，无畏契约等竞技 FPS 强烈推荐（参考游戏加加做法）'
    }
    $do = $null
    try { $do = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\DeliveryOptimization\Config' -ErrorAction SilentlyContinue).DODownloadMode } catch { }
    $rows += @{
        Id = 'deliveryopt'; Name = '关闭后台 P2P 更新偷带宽（防跳 ping）'; Admin = $true
        State = $(if ($do -eq 0) { '已关闭 P2P（游戏推荐）' } elseif ($null -eq $do) { '未检测到设置（默认开启）' } else { '系统默认（P2P 开启）' })
        Suggest = '关闭（减少后台偷上传带宽）'
        Desc = '关闭 Windows 更新交付优化的 P2P 分享：否则系统会在后台把已下载的更新上传给他人，挤占上行带宽，是竞技游戏跳 ping / 延迟波动的隐形元凶'
    }
    return ,$rows
}

function Set-PerfItems {
    <# 应用 / 恢复性能优化项。-Restore 恢复 Windows 默认。返回可读的报告文本。
       需要 HKLM 的项目（HAGS / 电源计划）由管理员上下文调用（GUI 走 UAC 提权）。#>
    param([string[]]$Ids, [switch]$Restore)
    $report = @()
    foreach ($id in $Ids) {
        switch ($id) {
            'gamemode' {
                try {
                    if (-not (Test-Path 'HKCU:\Software\Microsoft\GameBar')) { New-Item -Path 'HKCU:\Software\Microsoft\GameBar' -Force | Out-Null }
                    $v = if ($Restore) { 0 } else { 1 }
                    New-ItemProperty -Path 'HKCU:\Software\Microsoft\GameBar' -Name 'AutoGameModeEnabled' -Value $v -PropertyType DWord -Force | Out-Null
                    New-ItemProperty -Path 'HKCU:\Software\Microsoft\GameBar' -Name 'AllowAutoGameMode' -Value $v -PropertyType DWord -Force | Out-Null
                    $report += ('游戏模式: ' + $(if ($Restore) { '已关闭' } else { '已开启' }))
                } catch { $report += ('游戏模式: 设置失败 ' + $_.Exception.Message) }
            }
            'gamedvr' {
                try {
                    if ($Restore) {
                        New-ItemProperty -Path 'HKCU:\System\GameConfigStore' -Name 'GameDVR_Enabled' -Value 1 -PropertyType DWord -Force | Out-Null
                        $gd = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR'
                        if (-not (Test-Path $gd)) { New-Item -Path $gd -Force | Out-Null }
                        New-ItemProperty -Path $gd -Name 'AppCaptureEnabled' -Value 1 -PropertyType DWord -Force | Out-Null
                        $report += '后台录制: 已恢复默认（开启）'
                    } else {
                        if (-not (Test-Path 'HKCU:\System\GameConfigStore')) { New-Item -Path 'HKCU:\System\GameConfigStore' -Force | Out-Null }
                        New-ItemProperty -Path 'HKCU:\System\GameConfigStore' -Name 'GameDVR_Enabled' -Value 0 -PropertyType DWord -Force | Out-Null
                        $gd = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR'
                        if (-not (Test-Path $gd)) { New-Item -Path $gd -Force | Out-Null }
                        New-ItemProperty -Path $gd -Name 'AppCaptureEnabled' -Value 0 -PropertyType DWord -Force | Out-Null
                        $report += '后台录制: 已禁用（游戏性能提升）'
                    }
                } catch { $report += ('后台录制: 设置失败 ' + $_.Exception.Message) }
            }
            'hags' {
                try {
                    $k = 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers'
                    if (-not (Test-Path $k)) { New-Item -Path $k -Force | Out-Null }
                    $v = if ($Restore) { 1 } else { 2 }
                    New-ItemProperty -Path $k -Name 'HwSchMode' -Value $v -PropertyType DWord -Force | Out-Null
                    $report += ('硬件加速 GPU 计划: ' + $(if ($Restore) { '已关闭' } else { '已开启（重启后生效）' }))
                } catch { $report += ('硬件加速 GPU 计划: 设置失败（需要管理员权限）') }
            }
            'powerplan' {
                try {
                    $guid = if ($Restore) { '381b4222-f694-41f0-9685-ff5bb260df2e' } else { '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c' }
                    & powercfg.exe /setactive $guid 2>$null
                    if ($LASTEXITCODE -eq 0) { $report += ('电源计划: 已切换到 ' + $(if ($Restore) { '平衡' } else { '高性能' })) }
                    else { $report += '电源计划: 切换失败（此系统可能没有该计划，或需要管理员权限）' }
                } catch { $report += ('电源计划: 设置失败 ' + $_.Exception.Message) }
            }
            'bgapps' {
                try {
                    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications'
                    if (-not (Test-Path $k)) { New-Item -Path $k -Force | Out-Null }
                    $v = if ($Restore) { 0 } else { 1 }
                    New-ItemProperty -Path $k -Name 'GlobalUserDisabled' -Value $v -PropertyType DWord -Force | Out-Null
                    $report += ('后台应用: ' + $(if ($Restore) { '已恢复默认（启用）' } else { '已禁用（Store 应用不再后台常驻）' }))
                } catch { $report += ('后台应用: 设置失败 ' + $_.Exception.Message) }
            }
            'mmcss' {
                try {
                    $sp = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
                    $tg = "$sp\Tasks\Games"
                    if (-not (Test-Path $sp)) { New-Item -Path $sp -Force | Out-Null }
                    if (-not (Test-Path $tg)) { New-Item -Path $tg -Force | Out-Null }
                    if ($Restore) {
                        New-ItemProperty -Path $sp -Name 'SystemResponsiveness' -Value 20 -PropertyType DWord -Force | Out-Null
                        New-ItemProperty -Path $sp -Name 'NetworkThrottlingIndex' -Value 10 -PropertyType DWord -Force | Out-Null
                        New-ItemProperty -Path $tg -Name 'GPU Priority' -Value 8 -PropertyType DWord -Force | Out-Null
                        New-ItemProperty -Path $tg -Name 'Priority' -Value 2 -PropertyType DWord -Force | Out-Null
                        New-ItemProperty -Path $tg -Name 'Scheduling Category' -Value 'Medium' -PropertyType String -Force | Out-Null
                        New-ItemProperty -Path $tg -Name 'SFIO Priority' -Value 'Normal' -PropertyType String -Force | Out-Null
                        $report += '游戏调度 (MMCSS): 已恢复系统默认'
                    } else {
                        New-ItemProperty -Path $sp -Name 'SystemResponsiveness' -Value 0 -PropertyType DWord -Force | Out-Null
                        New-ItemProperty -Path $sp -Name 'NetworkThrottlingIndex' -Value 4294967295 -PropertyType DWord -Force | Out-Null
                        New-ItemProperty -Path $tg -Name 'GPU Priority' -Value 8 -PropertyType DWord -Force | Out-Null
                        New-ItemProperty -Path $tg -Name 'Priority' -Value 6 -PropertyType DWord -Force | Out-Null
                        New-ItemProperty -Path $tg -Name 'Scheduling Category' -Value 'High' -PropertyType String -Force | Out-Null
                        New-ItemProperty -Path $tg -Name 'SFIO Priority' -Value 'High' -PropertyType String -Force | Out-Null
                        $report += '游戏调度 (MMCSS): 已优化'
                    }
                } catch { $report += ('游戏调度 (MMCSS): 设置失败（需要管理员权限）') }
            }
            'ultimateplan' {
                try {
                    if ($Restore) {
                        & powercfg.exe /setactive 381b4222-f694-41f0-9685-ff5bb260df2e 2>$null
                        $report += '电源计划: 已切回平衡（卓越性能计划保留，可在控制面板手动删除）'
                    } else {
                        $null = & powercfg.exe -duplicatescheme e9a42b02-d5df-448d-aa00-03f14749eb61 2>$null
                        & powercfg.exe /setactive e9a42b02-d5df-448d-aa00-03f14749eb61 2>$null
                        if ($LASTEXITCODE -eq 0) { $report += '电源计划: 已启用卓越性能 (Ultimate Performance)' }
                        else { $report += '电源计划: 卓越性能启用失败（需要管理员权限）' }
                    }
                } catch { $report += ('卓越性能: 设置失败 ' + $_.Exception.Message) }
            }
            'visualeffects' {
                try {
                    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualFXSetting'
                    if (-not (Test-Path $k)) { New-Item -Path $k -Force | Out-Null }
                    $v = if ($Restore) { 0 } else { 2 }
                    New-ItemProperty -Path $k -Name 'VisualFXSetting' -Value $v -PropertyType DWord -Force | Out-Null
                    $report += ('视觉效果: ' + $(if ($Restore) { '已恢复默认（让 Windows 选择）' } else { '已设为最佳性能（注销或重启后生效）' }))
                } catch { $report += ('视觉效果: 设置失败 ' + $_.Exception.Message) }
            }
            'mouseaccel' {
                try {
                    $k = 'HKCU:\Control Panel\Mouse'
                    New-ItemProperty -Path $k -Name 'MouseSpeed' -Value $(if ($Restore) { 1 } else { 0 }) -PropertyType String -Force | Out-Null
                    New-ItemProperty -Path $k -Name 'MouseThreshold1' -Value $(if ($Restore) { 6 } else { 0 }) -PropertyType String -Force | Out-Null
                    New-ItemProperty -Path $k -Name 'MouseThreshold2' -Value $(if ($Restore) { 10 } else { 0 }) -PropertyType String -Force | Out-Null
                    $report += ('鼠标加速: ' + $(if ($Restore) { '已恢复系统默认' } else { '已关闭（FPS 瞄准更稳，注销或插拔鼠标后完全生效）' }))
                } catch { $report += ('鼠标加速: 设置失败 ' + $_.Exception.Message) }
            }
            'deliveryopt' {
                try {
                    $k = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\DeliveryOptimization\Config'
                    if (-not (Test-Path $k)) { New-Item -Path $k -Force | Out-Null }
                    $v = if ($Restore) { 1 } else { 0 }
                    New-ItemProperty -Path $k -Name 'DODownloadMode' -Value $v -PropertyType DWord -Force | Out-Null
                    $report += ('后台 P2P 偷带宽 (Delivery Optimization): ' + $(if ($Restore) { '已恢复默认（局域网共享）' } else { '已关闭（只通过 HTTP 下载，不再上传给他人）' }))
                } catch { $report += ('后台 P2P 偷带宽: 设置失败（需要管理员权限）') }
            }
        }
    }
    return ($report -join "`n")
}

# ---------------- 电竞模式：内存 / 刷新率 / 网络（P/Invoke 按需加载） ----------------
$script:USCriticalProcesses = @(
    'system', 'idle', 'csrss', 'smss', 'wininit', 'winlogon', 'services', 'lsass',
    'svchost', 'dwm', 'explorer', 'fontdrvhost', 'sihost', 'ctfmon', 'taskhostw',
    'conhost', 'wudfhost', 'memory compression', 'registry'
)

function Ensure-USNativeTypes {
    if (-not ('USNativeGame' -as [type])) {
        # 注意：结构体必须定义为顶层类型（嵌套类型在模块外的作用域解析不到）；
        # deviceName 为 null 的调用封装在 C# 包装方法里（PowerShell 传参会把 null 变成空串，
        # 且 .NET 4.8.1 起已移除 System.NullString）。
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public struct USMemoryStatusEx {
    public uint dwLength; public uint dwMemoryLoad;
    public ulong ullTotalPhys; public ulong ullAvailPhys; public ulong ullTotalPageFile;
    public ulong ullAvailPageFile; public ulong ullTotalVirtual; public ulong ullAvailVirtual; public ulong ullAvailExtendedVirtual;
}
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
public struct USDevmode {
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
    public short dmSpecVersion; public short dmDriverVersion; public short dmSize; public short dmDriverExtra;
    public int dmFields;
    public int dmPositionX; public int dmPositionY; public int dmDisplayOrientation; public int dmDisplayFixedOutput;
    public short dmColor; public short dmDuplex; public short dmYResolution; public short dmTTOption; public short dmCollate;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
    public short dmLogPixels; public int dmBitsPerPel; public int dmPelsWidth; public int dmPelsHeight;
    public int dmDisplayFlags; public int dmDisplayFrequency;
    public int dmICMMethod; public int dmICMIntent; public int dmMediaType; public int dmDitherType;
    public int dmReserved1; public int dmReserved2; public int dmPanningWidth; public int dmPanningHeight;
}
public static class USNativeGame {
    [DllImport("kernel32.dll")] public static extern bool GlobalMemoryStatusEx(ref USMemoryStatusEx b);
    [DllImport("psapi.dll", SetLastError = true)] public static extern bool EmptyWorkingSet(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool SetProcessWorkingSetSize(IntPtr h, IntPtr min, IntPtr max);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr OpenProcess(int a, bool i, int pid);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
    [DllImport("ntdll.dll")] public static extern int NtSetSystemInformation(int c, ref int i, int l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern bool EnumDisplaySettings(string n, int m, ref USDevmode d);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int ChangeDisplaySettings(ref USDevmode d, int f);
    // 包装方法：在 C# 内部传 true null（主显示器）
    public static bool EnumCurrentSettings(ref USDevmode d) { return EnumDisplaySettings(null, -1, ref d); }
    public static bool EnumModeByIndex(int i, ref USDevmode d) { return EnumDisplaySettings(null, i, ref d); }
    // 系统定时器分辨率（竞技 FPS 低延迟关键）：单位 100ns，5000 = 0.5ms
    [DllImport("ntdll.dll")] public static extern int NtSetTimerResolution(int DesiredResolution, bool SetResolution, out int CurrentResolution);
    [DllImport("ntdll.dll")] public static extern int NtQueryTimerResolution(out int Minimum, out int Maximum, out int Current);
}
'@
    }
}

function Test-USCriticalProcess {
    <# 判断进程名是否属于系统关键进程（受保护清单）。#>
    param([string]$Name)
    return ($script:USCriticalProcesses -contains ([string]$Name).ToLower())
}

function Set-GlobalTimerResolution {
    <# 请求 / 释放系统全局定时器分辨率（游戏加加 / TimerResolution 同款，竞技 FPS 低延迟关键）。
       默认（无开关）返回当前分辨率查询结果；-Enable 请求 0.5ms 并保持到本进程退出或 -Disable。
       单位微秒。Windows 默认约 15625µs（15.6ms），竞技游戏建议 500µs（0.5ms）。#>
    param([switch]$Enable, [switch]$Disable)
    Ensure-USNativeTypes
    $cur = 0
    if ($Disable) {
        [void][USNativeGame]::NtSetTimerResolution(0, $false, [ref]$cur)
        return @{ Ok = $true; Action = 'released'; CurrentUs = [Math]::Round($cur / 10.0, 2) }
    }
    if ($Enable) {
        $st = [USNativeGame]::NtSetTimerResolution(5000, $true, [ref]$cur)
        if ($st -eq 0) { return @{ Ok = $true; Action = 'set'; CurrentUs = [Math]::Round($cur / 10.0, 2) } }
        return @{ Ok = $false; Action = 'set'; Status = ('0x{0:X8}' -f ([uint32]$st)) }
    }
    $min = 0; $max = 0
    [void][USNativeGame]::NtQueryTimerResolution([ref]$min, [ref]$max, [ref]$cur)
    return @{ Ok = $true; Action = 'query'; CurrentUs = [Math]::Round($cur / 10.0, 2); MinUs = [Math]::Round($min / 10.0, 2); MaxUs = [Math]::Round($max / 10.0, 2) }
}

function Set-ValorantPriority {
    <# 把运行中的无畏契约 (VALORANT) 游戏进程设为高优先级，降低输入到渲染的调度延迟。
       不触碰 Vanguard 反作弊进程（vgc/vgtray）；仅在游戏运行时有效。返回报告文本。#>
    param([string[]]$ProcessNames = @('VALORANT-Win64-Shipping', 'VALORANT'))
    $found = 0
    foreach ($n in $ProcessNames) {
        try {
            foreach ($pr in @(Get-Process -Name $n -ErrorAction SilentlyContinue)) {
                try {
                    if ([int]$pr.PriorityClass -lt [int][System.Diagnostics.ProcessPriorityClass]::High) {
                        $pr.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::High
                        $found++
                    }
                } catch { }
            }
        } catch { }
    }
    if ($found -gt 0) { return "已把 {0} 个无畏契约进程提升为高优先级（游戏运行期间生效）" -f $found }
    return '未检测到运行中的无畏契约（VALORANT-Win64-Shipping）进程——请在游戏运行时再点此优化'
}

function Get-MemorySnapshot {
    <# 物理内存负载 / 可用 / 进程数（GlobalMemoryStatusEx） #>
    Ensure-USNativeTypes
    $b = New-Object USMemoryStatusEx
    $b.dwLength = [uint32][System.Runtime.InteropServices.Marshal]::SizeOf([type]'USMemoryStatusEx')
    [void][USNativeGame]::GlobalMemoryStatusEx([ref]$b)
    return @{
        LoadPct   = [int]$b.dwMemoryLoad
        TotalGB   = [math]::Round($b.ullTotalPhys / 1GB, 1)
        AvailGB   = [math]::Round($b.ullAvailPhys / 1GB, 2)
        ProcCount = @(Get-Process -ErrorAction SilentlyContinue).Count
    }
}

function Invoke-WorkingSetTrim {
    <# 释放所有可访问进程的工作集（游戏加速器通用做法；关键系统进程与受保护进程自动跳过）。
       返回 @{ BeforeGB; AfterGB; FreedMB; Trimmed }。#>
    Ensure-USNativeTypes
    $before = (Get-MemorySnapshot).AvailGB
    $trimmed = 0
    $me = $PID
    $neg1 = [IntPtr](-1)
    foreach ($p in (Get-Process -ErrorAction SilentlyContinue)) {
        $n = $p.ProcessName.ToLower()
        if ($script:USCriticalProcesses -contains $n) { continue }
        if ($p.Id -eq $me) { continue }
        try {
            # PROCESS_QUERY_INFORMATION (0x0400) | PROCESS_SET_QUOTA (0x0100) —— SetProcessWorkingSetSize 需要这两个权限
            $h = [USNativeGame]::OpenProcess(0x0500, $false, $p.Id)
            if ($h -ne [IntPtr]::Zero) {
                try {
                    # 先用标准 API（任务管理器同款）；psapi 的 EmptyWorkingSet 在部分系统上返回失败
                    $ok = [USNativeGame]::SetProcessWorkingSetSize($h, $neg1, $neg1)
                    if (-not $ok) { $ok = [USNativeGame]::EmptyWorkingSet($h) }
                    if ($ok) { $trimmed++ }
                } finally { [void][USNativeGame]::CloseHandle($h) }
            }
        } catch { }
    }
    Start-Sleep -Milliseconds 400
    $after = (Get-MemorySnapshot).AvailGB
    return @{ BeforeGB = $before; AfterGB = $after; FreedMB = [math]::Round(($after - $before) * 1024, 0); Trimmed = $trimmed }
}

function Invoke-StandbyPurge {
    <# 清理待机内存列表（NtSetSystemInformation / MemoryPurgeStandbyList）。
       需要管理员（SeProfileSingleProcessPrivilege）；失败时返回 NTSTATUS。#>
    Ensure-USNativeTypes
    $cmd = 4   # MemoryPurgeStandbyList
    $st = [USNativeGame]::NtSetSystemInformation(80, [ref]$cmd, 4)   # SystemMemoryListInformation = 80
    return @{ Ok = ($st -eq 0); Status = $st }
}

function Get-DisplayRefreshInfo {
    <# 主显示器当前 / 可达最高刷新率（同分辨率同色深下）。#>
    Ensure-USNativeTypes
    $size = [int16][System.Runtime.InteropServices.Marshal]::SizeOf([type]'USDevmode')
    $cur = New-Object USDevmode; $cur.dmSize = $size
    if (-not [USNativeGame]::EnumCurrentSettings([ref]$cur)) { return $null }
    $curW = $cur.dmPelsWidth; $curH = $cur.dmPelsHeight; $curBpp = $cur.dmBitsPerPel; $curHz = $cur.dmDisplayFrequency
    $maxHz = $curHz
    $tmp = New-Object USDevmode; $tmp.dmSize = $size
    $i = 0
    while ([USNativeGame]::EnumModeByIndex($i, [ref]$tmp)) {
        if ($tmp.dmPelsWidth -eq $curW -and $tmp.dmPelsHeight -eq $curH -and $tmp.dmBitsPerPel -eq $curBpp) {
            if ($tmp.dmDisplayFrequency -gt $maxHz) { $maxHz = $tmp.dmDisplayFrequency }
        }
        $i++
        if ($i -gt 400) { break }
    }
    return @{ Current = $curHz; Max = $maxHz; Width = $curW; Height = $curH }
}

function Set-DisplayRefresh {
    <# 临时切换主显示器刷新率（不写注册表，重启后自动还原，安全）。#>
    param([int]$Frequency)
    Ensure-USNativeTypes
    $size = [int16][System.Runtime.InteropServices.Marshal]::SizeOf([type]'USDevmode')
    $dm = New-Object USDevmode; $dm.dmSize = $size
    if (-not [USNativeGame]::EnumCurrentSettings([ref]$dm)) { return @{ Ok = $false; Msg = '无法读取当前显示模式' } }
    $dm.dmFields = 0x40000 -bor 0x80000 -bor 0x100000 -bor 0x400000   # BITSPERPEL | PELSWIDTH | PELSHEIGHT | DISPLAYFREQUENCY
    $dm.dmDisplayFrequency = [int]$Frequency
    $rc = [USNativeGame]::ChangeDisplaySettings([ref]$dm, 0)
    return @{ Ok = ($rc -eq 0); Msg = ('ChangeDisplaySettings 返回 ' + $rc) }
}

function Get-ActiveNetworkInfo {
    <# 当前活动网卡信息：优先选有 IPv4 默认网关的（避免 VPN 虚拟网卡抢先），再按速度排序。#>
    $nic = $null
    try {
        $cfg = @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object {
            $_.IPv4DefaultGateway -and $_.NetAdapter -and $_.NetAdapter.Status -eq 'Up' })
        if ($cfg.Count -gt 0) {
            $cfg = $cfg | Sort-Object { [double]($_.NetAdapter.LinkSpeed -replace '[^\d.]', '') } -Descending
            $nic = $cfg[0].NetAdapter
        }
    } catch { }
    if (-not $nic) {
        $nic = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' } |
               Sort-Object { [double]($_.LinkSpeed -replace '[^\d.]', '') } -Descending | Select-Object -First 1
    }
    if (-not $nic) { return $null }
    $ipcfg = Get-NetIPConfiguration -InterfaceIndex $nic.ifIndex -ErrorAction SilentlyContinue
    $v4 = $null; $gw = $null
    try { $v4 = @($ipcfg.IPv4Address)[0].IPAddress } catch { }
    try { $gw = @($ipcfg.IPv4DefaultGateway)[0].NextHop } catch { }
    $dns = @()
    try { $dns = @(Get-DnsClientServerAddress -InterfaceIndex $nic.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses } catch { }
    return @{
        Name = $nic.Name; Desc = $nic.InterfaceDescription; Link = [string]$nic.LinkSpeed
        IP = $v4; Gateway = $gw; DNS = ($dns -join ', '); IfIndex = $nic.ifIndex; Guid = $nic.InterfaceGuid
    }
}

function Test-PingLatency {
    <# 多目标延迟测试（各 5 发，第 1 发为 ARP/路由预热不计入统计）：返回 目标/平均/最低/丢包。#>
    param([string[]]$Targets)
    $out = @()
    foreach ($t in $Targets) {
        if (-not $t) { continue }
        $times = @(); $lost = 0; $sent = 0
        for ($i = 0; $i -lt 5; $i++) {
            try {
                $p = New-Object System.Net.NetworkInformation.Ping
                $r = $p.Send($t, 1500)
                if ($i -eq 0) { Start-Sleep -Milliseconds 120; continue }   # 预热包不计入
                $sent++
                if ($r.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) { $times += [double]$r.RoundtripTime } else { $lost++ }
            } catch { if ($i -gt 0) { $lost++ } }
            Start-Sleep -Milliseconds 120
        }
        $avg = if ($times.Count) { [math]::Round(($times | Measure-Object -Average).Average, 0) } else { -1 }
        $min = if ($times.Count) { [math]::Round(($times | Measure-Object -Minimum).Minimum, 0) } else { -1 }
        $out += @{ Target = $t; Avg = $avg; Min = $min; Loss = $lost; Sent = $sent }
    }
    return ,$out
}

function Test-DnsSpeed {
    <# 公共 DNS 测速（各 4 次域名解析，第 1 次预热，取中位数），按延迟升序返回。#>
    param([string]$TestName = 'www.qq.com')
    $servers = @('223.5.5.5', '119.29.29.29', '114.114.114.114', '180.76.76.76', '1.1.1.1', '8.8.8.8')
    $out = @()
    foreach ($s in $servers) {
        $ms = @()
        for ($i = 0; $i -lt 4; $i++) {
            try {
                $t = [System.Diagnostics.Stopwatch]::StartNew()
                Resolve-DnsName -Server $s -Name $TestName -DnsOnly -NoHostsFile -QuickTimeout -ErrorAction Stop | Out-Null
                $t.Stop()
                if ($i -gt 0) { $ms += $t.Elapsed.TotalMilliseconds }   # 首次预热不计入
            } catch { }
            Start-Sleep -Milliseconds 80
        }
        $med = if ($ms.Count) { [math]::Round(($ms | Sort-Object)[[int][math]::Floor($ms.Count / 2)], 0) } else { -1 }
        $out += @{ Server = $s; AvgMs = $med; Queries = $ms.Count }
    }
    return @($out | Sort-Object { if ($_.AvgMs -lt 0) { 99999 } else { $_.AvgMs } })
}

function Get-CurrentDns {
    param([int]$IfIndex)
    return @(Get-DnsClientServerAddress -InterfaceIndex $IfIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses
}

function Set-InterfaceDns {
    <# 设置 / 还原网卡 DNS（空列表 = 恢复自动获取）。需要管理员。#>
    param([int]$IfIndex, [string[]]$Servers)
    if ($Servers -and $Servers.Count -gt 0) {
        Set-DnsClientServerAddress -InterfaceIndex $IfIndex -ServerAddresses $Servers -ErrorAction Stop
    } else {
        Set-DnsClientServerAddress -InterfaceIndex $IfIndex -ResetServerAddresses -ErrorAction Stop
    }
}

function Test-NagleState {
    param([string]$Guid)
    $k = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\' + $Guid
    $v = Get-ItemProperty -Path $k -ErrorAction SilentlyContinue
    return [bool]($v -and $v.TcpAckFrequency -eq 1 -and $v.TCPNoDelay -eq 1)
}

function Set-NagleOptimized {
    <# 游戏 TCP 参数（关闭 Nagle：TcpAckFrequency=1 + TCPNoDelay=1，仅活动网卡）。#>
    param([string]$Guid, [bool]$Optimized)
    $k = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\' + $Guid
    if (-not (Test-Path $k)) { return $false }
    if ($Optimized) {
        New-ItemProperty -Path $k -Name 'TcpAckFrequency' -Value 1 -PropertyType DWord -Force | Out-Null
        New-ItemProperty -Path $k -Name 'TCPNoDelay' -Value 1 -PropertyType DWord -Force | Out-Null
    } else {
        Remove-ItemProperty -Path $k -Name 'TcpAckFrequency' -ErrorAction SilentlyContinue
        Remove-ItemProperty -Path $k -Name 'TCPNoDelay' -ErrorAction SilentlyContinue
    }
    return $true
}

function Get-NetConnSummary {
    <# 按进程聚合当前 TCP 已建立连接数与 UDP 端点，帮助定位后台偷偷联网/挤占带宽的程序。
       注意：这是「连接数」近似反映联网活跃度，不等同于实时网络速率（下载器可能只开 1~2 条连接就满速）。
       返回按连接数降序的列表：@{ Name; PID; Tcp; Udp; Total; Hint }。#>
    param([int]$Top = 20)

    $name = @{}
    foreach ($p in Get-Process -ErrorAction SilentlyContinue) { $name[$p.Id] = $p.ProcessName }

    $tcp = @{}
    try {
        foreach ($c in Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue) {
            $id = [int]$c.OwningProcess
            if ($id -le 0) { continue }
            if ($tcp.ContainsKey($id)) { $tcp[$id]++ } else { $tcp[$id] = 1 }
        }
    } catch { }
    $udp = @{}
    try {
        foreach ($u in Get-NetUDPEndpoint -ErrorAction SilentlyContinue) {
            $id = [int]$u.OwningProcess
            if ($id -le 0) { continue }
            if ($udp.ContainsKey($id)) { $udp[$id]++ } else { $udp[$id] = 1 }
        }
    } catch { }

    $hintMap = @{
        'svchost'                 = '系统服务宿主（Windows 更新 / Delivery Optimization 等）'
        'System'                  = '系统内核（含部分后台联网）'
        'OneDrive'                = 'OneDrive 云同步'
        'Steam'                   = 'Steam 客户端（可能后台更新游戏）'
        'steamwebhelper'          = 'Steam 网页组件'
        'Thunder'                 = '迅雷（可能后台下载/上传）'
        'ThunderService'          = '迅雷后台服务'
        'BaiduNetdisk'            = '百度网盘'
        'WeChat'                  = '微信'
        'QQ'                      = 'QQ'
        'msedge'                  = 'Edge 浏览器（较多后台标签）'
        'chrome'                  = 'Chrome 浏览器（较多后台标签）'
        'firefox'                 = 'Firefox 浏览器'
        'VALORANT-Win64-Shipping' = '无畏契约（游戏主进程）'
        'VALORANT'                = '无畏契约（游戏）'
        'RiotClientServices'      = 'Riot 客户端'
        'tencentdl'               = '腾讯下载器'
        'utorrent'                = 'uTorrent（BT 上传）'
        'qbittorrent'             = 'qBittorrent（BT 上传）'
    }

    $rows = @(foreach ($id in @($tcp.Keys + $udp.Keys | Sort-Object -Unique)) {
        $tc = if ($tcp.ContainsKey($id)) { $tcp[$id] } else { 0 }
        $uc = if ($udp.ContainsKey($id)) { $udp[$id] } else { 0 }
        $nm = if ($name.ContainsKey($id)) { $name[$id] } else { ('PID-' + $id) }
        [pscustomobject]@{
            Name  = $nm; PID = $id; Tcp = $tc; Udp = $uc; Total = ($tc + $uc)
            Hint  = $(if ($hintMap.ContainsKey($nm)) { $hintMap[$nm] } else { '' })
        }
    })
    return @($rows | Sort-Object Total -Descending | Select-Object -First $Top)
}

# ---------------- 官方磁盘清理（VolumeCaches + cleanmgr，借鉴 Windows 自带磁盘清理机制） ----------------
function Invoke-OfficialDiskCleanup {
    <# 借鉴 Windows 自带"磁盘清理"的官方机制：
       在 VolumeCaches 各清理处理器键写 StateFlags0001，再运行 cleanmgr /sagerun:1。
       只启用白名单内的安全处理器（不碰"以前的 Windows 安装"等高危项）；需要管理员上下文。#>
    $root = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches'
    $safeHandlers = @(
        'Temporary Files', 'Thumbnail Cache', 'DirectX Shader Cache',
        'Delivery Optimization Files', 'Recycle Bin', 'Windows Upgrade Log Files',
        'System error memory dump files', 'System error minidump files',
        'Windows Error Reporting Files', 'Temporary Setup Files',
        'Old ChkDsk Files', 'Setup Log Files'
    )
    $lines = @()
    try {
        if (-not (Test-Path $root)) { return '此系统没有磁盘清理处理器注册表（VolumeCaches）。' }
        foreach ($k in (Get-ChildItem $root)) {
            $on = $safeHandlers -contains $k.PSChildName
            try {
                New-ItemProperty -Path $k.PSPath -Name 'StateFlags0001' -Value $(if ($on) { 2 } else { 0 }) -PropertyType DWord -Force | Out-Null
                if ($on) { $lines += ('  已选择官方类别: ' + $k.PSChildName) }
            } catch { }
        }
        $p = Start-Process -FilePath cleanmgr.exe -ArgumentList '/sagerun:1' -Wait -PassThru
        $lines += ('cleanmgr 退出码: ' + $p.ExitCode)
        return ($lines -join "`n")
    } catch {
        return ('官方磁盘清理失败: ' + $_.Exception.Message)
    }
}

# ---------------- 开机启动项管理 ----------------
function Get-StartupItemList {
    <# 枚举开机启动项：注册表 Run 键（含本工具的禁用备份）+ 当前用户启动文件夹。
       返回 @{ Name; Cmd; Loc; Admin; Kind('reg'|'lnk'); Disabled }。#>
    $items = @()
    $runSources = @(
        @{ Loc = 'HKCU Run';      Key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'; Admin = $false },
        @{ Loc = 'HKLM Run';      Key = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run'; Admin = $true },
        @{ Loc = 'HKLM Run 32位'; Key = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Admin = $true }
    )
    foreach ($src in $runSources) {
        try {
            $props = Get-ItemProperty -Path $src.Key -ErrorAction SilentlyContinue
            if ($props) {
                foreach ($p in $props.PSObject.Properties) {
                    if ($p.Name -like 'PS*') { continue }
                    $items += @{ Name = $p.Name; Cmd = [string]$p.Value; Loc = $src.Loc; Admin = $src.Admin; Kind = 'reg'; Disabled = $false }
                }
            }
        } catch { }
    }
    # 本工具禁用后的备份（恢复用）
    foreach ($locName in @('HKCU Run', 'HKLM Run', 'HKLM Run 32位')) {
        try {
            $props = Get-ItemProperty -Path ('HKCU:\Software\UpdateScan\StartupBackup\' + $locName) -ErrorAction SilentlyContinue
            if ($props) {
                foreach ($p in $props.PSObject.Properties) {
                    if ($p.Name -like 'PS*') { continue }
                    $items += @{ Name = $p.Name; Cmd = [string]$p.Value; Loc = $locName; Admin = ($locName -ne 'HKCU Run'); Kind = 'reg'; Disabled = $true }
                }
            }
        } catch { }
    }
    # 当前用户启动文件夹
    try {
        $su = [Environment]::GetFolderPath('Startup')
        foreach ($f in @(Get-ChildItem $su -Filter '*.lnk' -ErrorAction SilentlyContinue)) {
            $items += @{ Name = $f.BaseName; Cmd = $f.FullName; Loc = '启动文件夹'; Admin = $false; Kind = 'lnk'; Disabled = $false }
        }
        $bkDir = Join-Path $env:USERPROFILE 'UpdateScan\StartupBackup'
        foreach ($f in @(Get-ChildItem $bkDir -Filter '*.lnk' -ErrorAction SilentlyContinue)) {
            $items += @{ Name = $f.BaseName; Cmd = $f.FullName; Loc = '启动文件夹'; Admin = $false; Kind = 'lnk'; Disabled = $true }
        }
    } catch { }
    return $items
}

function Set-StartupItemState {
    <# 启用 / 禁用一个启动项。禁用 = 把注册表值或快捷方式移入本工具的备份区（可随时恢复）。
       返回 @{ Ok; Msg }。HKLM 项需要管理员上下文。#>
    param([string]$Loc, [string]$Name, [bool]$Disabled)
    $res = @{ Ok = $false; Msg = '' }
    try {
        if ($Loc -eq '启动文件夹') {
            $su    = [Environment]::GetFolderPath('Startup')
            $bkDir = Join-Path $env:USERPROFILE 'UpdateScan\StartupBackup'
            if ($Disabled) {
                $src = Join-Path $su ($Name + '.lnk')
                if (-not (Test-Path -LiteralPath $src)) { $res.Msg = '快捷方式不存在（可能已被移除）'; return $res }
                New-Item -ItemType Directory -Path $bkDir -Force | Out-Null
                Move-Item -LiteralPath $src -Destination (Join-Path $bkDir ($Name + '.lnk')) -Force
            } else {
                $src = Join-Path $bkDir ($Name + '.lnk')
                if (-not (Test-Path -LiteralPath $src)) { $res.Msg = '备份数据不存在'; return $res }
                Move-Item -LiteralPath $src -Destination (Join-Path $su ($Name + '.lnk')) -Force
            }
            $res.Ok = $true; return $res
        }
        $keyMap = @{
            'HKCU Run'      = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
            'HKLM Run'      = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run'
            'HKLM Run 32位' = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'
        }
        $liveKey = $keyMap[$Loc]
        $bkKey   = 'HKCU:\Software\UpdateScan\StartupBackup\' + $Loc
        if ($Disabled) {
            $props = Get-ItemProperty -Path $liveKey -ErrorAction SilentlyContinue
            $val = $props.$Name
            if ($null -eq $val) { $res.Msg = '启动项不存在（可能已被卸载程序移除）'; return $res }
            if (-not (Test-Path $bkKey)) { New-Item -Path $bkKey -Force | Out-Null }
            New-ItemProperty -Path $bkKey -Name $Name -Value $val -PropertyType String -Force | Out-Null
            Remove-ItemProperty -Path $liveKey -Name $Name -ErrorAction Stop
        } else {
            $props = Get-ItemProperty -Path $bkKey -ErrorAction SilentlyContinue
            $val = $props.$Name
            if ($null -eq $val) { $res.Msg = '备份数据不存在'; return $res }
            if (-not (Test-Path $liveKey)) { New-Item -Path $liveKey -Force | Out-Null }
            New-ItemProperty -Path $liveKey -Name $Name -Value $val -PropertyType String -Force | Out-Null
            Remove-ItemProperty -Path $bkKey -Name $Name -ErrorAction SilentlyContinue
        }
        $res.Ok = $true; return $res
    } catch {
        $res.Msg = $_.Exception.Message
        return $res
    }
}

# ---------------- 垃圾清理 ----------------
function Get-JunkCategories {
    <# 垃圾类别定义：Default = 常规清理时默认勾选（全部为可安全删除的项；
       回收站与传递优化默认不勾选）。 #>
    @(
        @{ Id = 'usertemp'; Name = '用户临时文件'; Default = $true
           Desc = '当前用户 TEMP 目录里的临时文件（正在使用的文件会自动跳过）'
           Paths = @($env:TEMP) },
        @{ Id = 'wintemp'; Name = 'Windows 系统临时文件'; Default = $true
           Desc = '系统 TEMP 目录；部分系统文件需要管理员权限才能删除'
           Paths = @((Join-Path $env:SystemRoot 'Temp')) },
        @{ Id = 'wucache'; Name = 'Windows 更新下载缓存'; Default = $true
           Desc = '更新安装完成后的安装包残留；系统正在下载更新时会自动跳过'
           Paths = @((Join-Path $env:SystemRoot 'SoftwareDistribution\Download')) },
        @{ Id = 'thumbs'; Name = '缩略图缓存'; Default = $true
           Desc = '资源管理器缩略图缓存，删除后首次打开文件夹会稍慢并自动重建'
           Paths = @((Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Explorer')); Filter = 'thumbcache_*.db' },
        @{ Id = 'werdump'; Name = '错误报告与崩溃转储'; Default = $true
           Desc = 'Windows 错误报告队列与程序崩溃转储文件'
           Paths = @((Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\WER\ReportQueue'),
                     (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\WER\ReportArchive'),
                     (Join-Path $env:LOCALAPPDATA 'CrashDumps'),
                     (Join-Path $env:SystemRoot 'Minidump'))
           Files = @((Join-Path $env:SystemRoot 'MEMORY.DMP')) },
        @{ Id = 'shadercache'; Name = '着色器缓存'; Default = $false
           Desc = 'DirectX / 显卡驱动着色器缓存，清理后游戏首次加载会稍慢并自动重建'
           Paths = @((Join-Path $env:LOCALAPPDATA 'D3DSCache'),
                     (Join-Path $env:LOCALAPPDATA 'NVIDIA\DXCache'),
                     (Join-Path $env:LOCALAPPDATA 'NVIDIA\GLCache'),
                     (Join-Path $env:LOCALAPPDATA 'AMD\DxCache'),
                     (Join-Path $env:LOCALAPPDATA 'AMD\Dx9Cache'),
                     (Join-Path $env:LOCALAPPDATA 'AMD\DxcCache')) },
        @{ Id = 'cbslogs'; Name = '系统更新日志 (CBS)'; Default = $false
           Desc = '组件安装日志，故障排查后可清；保护窗内的新日志不会动；部分文件需管理员权限'
           Paths = @((Join-Path $env:SystemRoot 'Logs\CBS')) },
        @{ Id = 'windowsold'; Name = '旧系统备份 (Windows.old)'; Default = $false
           Desc = '重装 / 升级后保留的旧系统；确认不再需要回滚后再清，删除需要管理员权限'
           Paths = @("$env:SystemDrive\Windows.old"); WindowsOld = $true },
        @{ Id = 'docache'; Name = '传递优化缓存'; Default = $false
           Desc = 'Windows 更新 P2P 分发缓存；走系统接口清理，需要管理员权限'
           DO = $true },
        @{ Id = 'recycle'; Name = '回收站'; Default = $false
           Desc = '清空回收站——里面的文件将无法还原，请先确认没有误删待恢复的内容！'
           RecycleBin = $true }
    )
}

function Measure-PathJunk {
    # 统计一个目录（可带文件名过滤）里"可安全清理"的文件总大小与数量；无权限的部分静默跳过。
    # MinAgeHours > 0 时，修改时间晚于保护窗的文件不计入（它们可能是正在使用的安装包 / 下载）。
    # 跳过符号链接 / junction（ReparsePoint），防止统计越界到目标目录。
    param([string]$Path, [string]$Filter, [double]$MinAgeHours = 0)
    $bytes = [long]0; $count = 0; $recent = 0
    $cutoff = (Get-Date).AddHours(-$MinAgeHours)
    try {
        if (-not (Test-Path -LiteralPath $Path)) { return @{ Bytes = 0; Count = 0; Recent = 0 } }
        $items = if ($Filter) { @(Get-ChildItem -LiteralPath $Path -Filter $Filter -Recurse -Force -ErrorAction SilentlyContinue) }
                 else        { @(Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue) }
        foreach ($it in $items) {
            if ($it.PSIsContainer) { continue }
            if ($it.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
            if ($MinAgeHours -gt 0 -and $it.LastWriteTime -gt $cutoff) { $recent++; continue }
            $bytes += $it.Length; $count++
        }
    } catch { }
    return @{ Bytes = $bytes; Count = $count; Recent = $recent }
}

function Measure-RecycleBinJunk {
    # 统计回收站内容（文件系统方式；仅能完整统计当前用户可见的部分）
    $bytes = [long]0; $count = 0
    try {
        $rbRoot = "$env:SystemDrive\`$Recycle.Bin"
        if (Test-Path -LiteralPath $rbRoot) {
            foreach ($f in @(Get-ChildItem -LiteralPath $rbRoot -Recurse -Force -ErrorAction SilentlyContinue)) {
                if ($f.PSIsContainer) { continue }
                if ($f.Name -like '$I*') { continue }   # $I 开头是元数据，不计入体积
                $bytes += $f.Length; $count++
            }
        }
    } catch { }
    return @{ Bytes = $bytes; Count = $count }
}

function Measure-JunkCategory {
    param($Category, [double]$MinAgeHours = 0)
    if ($Category.RecycleBin) { return (Measure-RecycleBinJunk) }
    if ($Category.DO) {
        $m = Measure-PathJunk -Path (Join-Path $env:SystemRoot 'ServiceProfiles\NetworkService\AppData\Local\Microsoft\DeliveryOptimization\Cache') -MinAgeHours $MinAgeHours
        if ($m.Bytes -le 0) { $m.Note = '无缓存，或需要管理员权限才能统计' }
        return $m
    }
    $bytes = [long]0; $count = 0; $recent = 0
    foreach ($p in @($Category.Paths)) {
        if ($p -and (Test-Path -LiteralPath $p)) {
            $pm = Measure-PathJunk -Path $p -Filter $Category.Filter -MinAgeHours $MinAgeHours
            $bytes += $pm.Bytes; $count += $pm.Count; $recent += $pm.Recent
        }
    }
    foreach ($f in @($Category.Files)) {
        if ($f -and (Test-Path -LiteralPath $f)) {
            try {
                $fi = Get-Item -LiteralPath $f -Force -ErrorAction Stop
                if ($MinAgeHours -le 0 -or $fi.LastWriteTime -le (Get-Date).AddHours(-$MinAgeHours)) { $bytes += $fi.Length; $count++ } else { $recent++ }
            } catch { }
        }
    }
    return @{ Bytes = $bytes; Count = $count; Recent = $recent }
}

function Invoke-JunkScan {
    <# 扫描若干垃圾类别，返回 hashtable：类别Id -> @{ Bytes; Count; Recent; Note? }。
       MinAgeHours：只统计修改时间早于该保护窗的文件（0 = 不限）。#>
    param([string[]]$CategoryIds = $null, [double]$MinAgeHours = 0)
    $out = @{}
    foreach ($c in (Get-JunkCategories)) {
        if ($CategoryIds -and @($CategoryIds) -notcontains $c.Id) { continue }
        $out[$c.Id] = Measure-JunkCategory -Category $c -MinAgeHours $MinAgeHours
    }
    return $out
}

# 清理护栏：这些位置绝不允许被"垃圾清理"触碰（纵深防御，即使类别定义被改坏也不会误删）
$script:USJunkNeverClean = @(
    { $env:SystemRoot }, { ${env:ProgramFiles} }, { ${env:ProgramFiles(x86)} },
    { $env:ProgramData }, { $env:USERPROFILE }, { $env:USERPROFILE + '\Documents' },
    { $env:USERPROFILE + '\Desktop' }, { $env:USERPROFILE + '\Downloads' },
    { 'C:\Windows\Installer' }, { 'C:\Windows\WinSxS' }, { 'C:\Windows\Prefetch' }
)

function Test-JunkPathSafe {
    param([string]$Path)
    # 路径不存在 = 没有可清理的内容，视为安全（不算护栏命中）
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    try {
        $full = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path.TrimEnd('\')
        if ($full -match '^[A-Za-z]:$') { return $false }
        foreach ($fn in $script:USJunkNeverClean) {
            $b = (& $fn)
            if ($b -and ($full -ieq (([string]$b).TrimEnd('\')))) { return $false }
        }
        return $true
    } catch { return $false }
}

function Invoke-JunkCleanup {
    <# 清理若干垃圾类别：先测后删再测，如实报告释放体积与跳过原因。
       MinAgeHours：文件保护窗，修改时间晚于它的文件一律跳过（默认 24 小时）。
       AuditLogPath：可选审计日志，逐类别追加记录。
       $Queue 可选：提供时进度写 @{ kind='log'; text=... }（GUI 消息格式），否则直接 Write-Host。#>
    param([string[]]$CategoryIds, $Queue = $null, [double]$MinAgeHours = 24, [string]$AuditLogPath = '')
    function US-JunkLog { param([string]$Text) if ($Queue) { $Queue.Enqueue(@{ kind = 'log'; text = $Text }) } else { Write-Host $Text } }
    function US-Audit { param([string]$Line) if ($AuditLogPath) { try { Add-Content -Path $AuditLogPath -Value $Line -Encoding UTF8 } catch { } } }
    $totalFreed = [long]0
    $totalRecent = 0
    $summary = @()
    US-Audit (('==== UpdateScan 垃圾清理  {0}  (保护窗 {1} 小时) ====' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $MinAgeHours))
    foreach ($c in (Get-JunkCategories)) {
        if (@($CategoryIds) -notcontains $c.Id) { continue }
        US-JunkLog ('[清理] {0} …' -f $c.Name)
        $freed = [long]0; $note = ''; $recentSkipped = 0
        if ($c.DO) {
            try {
                if (Get-Command Delete-DeliveryOptimizationCache -ErrorAction SilentlyContinue) {
                    Delete-DeliveryOptimizationCache -Force -ErrorAction Stop
                    $note = '已通过系统接口清理'
                } else {
                    $note = '此系统不支持传递优化清理接口'
                }
            } catch {
                $note = ('清理失败（需要管理员权限）: ' + $_.Exception.Message)
            }
        } elseif ($c.RecycleBin) {
            $before = Measure-JunkCategory -Category $c
            try { Clear-RecycleBin -Force -ErrorAction Stop } catch { $note = '清空失败（可能被组策略禁止）' }
            $after = Measure-JunkCategory -Category $c
            $freed = [Math]::Max(0, [long]$before.Bytes - [long]$after.Bytes)
        } else {
            # 护栏：类别路径命中保护名单时整类跳过
            foreach ($p in @($c.Paths)) {
                if ($p -and -not (Test-JunkPathSafe -Path $p)) {
                    $note = '路径命中安全护栏，已跳过'
                    US-JunkLog ('    [护栏] {0} 在保护名单中，跳过' -f $p)
                }
            }
            if (-not $note) {
                $before = Measure-JunkCategory -Category $c -MinAgeHours $MinAgeHours
                $cutoff = (Get-Date).AddHours(-$MinAgeHours)
                foreach ($p in @($c.Paths)) {
                    if (-not $p -or -not (Test-Path -LiteralPath $p)) { continue }
                    $children = @(Get-ChildItem -LiteralPath $p -Force -ErrorAction SilentlyContinue)
                    if ($c.Filter) { $children = @($children | Where-Object { $_.Name -like $c.Filter }) }
                foreach ($ch in $children) {
                    # 符号链接 / junction 只删链接本身，绝不递归进目标（防误删链接指向的内容）
                    if ($ch.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                        try { Remove-Item -LiteralPath $ch.FullName -Force -ErrorAction Stop } catch { }
                        continue
                    }
                    # 新文件保护：刚生成 / 刚修改的文件可能是正在使用的安装包、下载缓存，一律跳过
                    if ($MinAgeHours -gt 0 -and $ch.LastWriteTime -gt $cutoff) { $recentSkipped++; continue }
                    # 逐个删除：被占用 / 无权限的文件自动跳过，不影响其余
                    try { Remove-Item -LiteralPath $ch.FullName -Recurse -Force -ErrorAction Stop } catch { }
                }
                }
                foreach ($f in @($c.Files)) {
                    if ($f -and (Test-Path -LiteralPath $f)) {
                        try {
                            $fi = Get-Item -LiteralPath $f -Force -ErrorAction Stop
                            if ($MinAgeHours -le 0 -or $fi.LastWriteTime -le $cutoff) { Remove-Item -LiteralPath $f -Force -ErrorAction Stop } else { $recentSkipped++ }
                        } catch { }
                    }
                }
                $after = Measure-JunkCategory -Category $c -MinAgeHours $MinAgeHours
                $freed = [Math]::Max(0, [long]$before.Bytes - [long]$after.Bytes)
                if ($freed -le 0 -and $before.Count -gt 0) { $note = '没有可删除的文件（可能需要管理员权限或文件被占用）' }
                elseif ($after.Count -gt 0) { $note = ('部分文件被占用或无权限，剩余 {0} 个' -f $after.Count) }
            }
        }
        $totalRecent += $recentSkipped
        $stateLine = ('    {0}: 释放 {1:N1} MB{2}{3}' -f $c.Name, ($freed / 1MB),
                      $(if ($recentSkipped -gt 0) { '，按保护窗跳过新文件 ' + $recentSkipped + ' 个' } else { '' }),
                      $(if ($note) { '（' + $note + '）' } else { '' }))
        US-JunkLog $stateLine
        US-Audit (('类别={0} | 释放MB={1:N1} | 跳过新文件={2} | 备注={3}' -f $c.Name, ($freed / 1MB), $recentSkipped, $note))
        $totalFreed += $freed
        $summary += @{ Id = $c.Id; Name = $c.Name; Freed = $freed; Note = $note }
    }
    US-Audit (('合计释放MB={0:N1} | 跳过新文件={1}' -f ($totalFreed / 1MB), $totalRecent))
    US-JunkLog ('[清理] 全部完成，共释放 {0:N1} MB{1}' -f ($totalFreed / 1MB),
                $(if ($totalRecent -gt 0) { '（按保护窗跳过新文件 ' + $totalRecent + ' 个）' } else { '' }))
    return @{ FreedBytes = $totalFreed; Summary = $summary; RecentSkipped = $totalRecent }
}

# ---------------- 强制删除 ----------------
function Invoke-ForceDelete {
    <# 强制删除文件 / 文件夹：
       1) 常规强删（Remove-Item -Force，可处理只读 / 隐藏）
       2) 失败则清属性 + takeown 取得所有权 + icacls 授予完全控制后再删
       3) 仍被占用则排程在下次重启时自动删除（MoveFileEx -> PendingFileRenameOperations，需管理员）
       返回 @{ Ok; Msg; Scheduled; Path }。系统关键目录被拒绝删除。#>
    param([string]$TargetPath, $Queue = $null)
    function US-ForceLog { param([string]$Text) if ($Queue) { $Queue.Enqueue(@{ kind = 'log'; text = $Text }) } else { Write-Host $Text } }
    $res = @{ Ok = $false; Msg = ''; Scheduled = $false; Path = '' }
    try {
        $p = ([string]$TargetPath).Trim().Trim('"').Trim()
        $res.Path = $p
        if (-not $p) { $res.Msg = '路径为空'; return $res }
        if (-not (Test-Path -LiteralPath $p)) { $res.Msg = '路径不存在'; return $res }
        $full = (Resolve-Path -LiteralPath $p).Path

        # 安全护栏：磁盘根目录与系统关键目录绝不删除
        if ($full -match '^[A-Za-z]:\\?$') { $res.Msg = '拒绝操作：不能删除磁盘根目录'; return $res }
        $blocked = @($env:SystemRoot, ${env:ProgramFiles}, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:USERPROFILE)
        foreach ($b in $blocked) {
            if ($b -and ($full.TrimEnd('\') -ieq $b.TrimEnd('\'))) {
                $res.Msg = ('拒绝操作：{0} 是系统关键目录' -f $b)
                return $res
            }
        }

        US-ForceLog ('[强删] 目标: {0}' -f $full)
        # 1) 常规强删
        try { Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction Stop } catch { }
        if (-not (Test-Path -LiteralPath $full)) { $res.Ok = $true; $res.Msg = '已删除'; return $res }

        # 2) 清属性 + 取得所有权 + 授予完全控制后再删
        US-ForceLog '[强删] 常规删除失败，尝试清属性并取得所有权…'
        try {
            & attrib.exe -r -s -h "$full" 2>$null
            if (Test-Path -LiteralPath $full -PathType Container) { & attrib.exe -r -s -h "$full\*" /s /d 2>$null }
        } catch { }
        try {
            if (Test-Path -LiteralPath $full -PathType Container) { & takeown.exe /f "$full" /r /d y 2>&1 | Out-Null }
            else { & takeown.exe /f "$full" 2>&1 | Out-Null }
        } catch { }
        try { & icacls.exe "$full" /grant "*S-1-5-32-544:(OI)(CI)F" /t /c /q 2>&1 | Out-Null } catch { }
        try { Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction Stop } catch { }
        if (-not (Test-Path -LiteralPath $full)) { $res.Ok = $true; $res.Msg = '已强制删除（取得所有权后）'; return $res }

        # 3) 排程重启删除（MoveFileEx 延迟到下次重启；需要管理员权限）
        US-ForceLog '[强删] 仍被占用，尝试排程在下次重启时自动删除…'
        if (-not ('USNativeFile' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class USNativeFile {
    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    public static extern bool MoveFileEx(string lpExistingFileName, string lpNewFileName, int dwFlags);
}
'@
        }
        $scheduled = 0
        $targets = @()
        if (Test-Path -LiteralPath $full -PathType Container) {
            # 最深优先：先文件、再由深到浅的子目录、最后目录本身
            $targets += @(Get-ChildItem -LiteralPath $full -Recurse -Force -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
            $targets += @(Get-ChildItem -LiteralPath $full -Recurse -Force -Directory -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending | ForEach-Object { $_.FullName })
            $targets += $full
        } else {
            $targets = @($full)
        }
        foreach ($t in $targets) {
            # 备份参数必须传真 null：PowerShell 会把 $null 转成 ""，.NET 视 "" 为非法路径
            try { if ([USNativeFile]::MoveFileEx($t, [System.NullString]::Value, 4)) { $scheduled++ } } catch { }
        }
        if ($scheduled -gt 0) {
            $res.Ok = $true; $res.Scheduled = $true
            $res.Msg = ('文件被占用，已排程 {0} 项在下次重启时自动删除' -f $scheduled)
        } else {
            $res.Msg = '无法删除：文件被系统占用，且排程重启删除需要管理员权限（可在弹窗中选择以管理员身份重试）'
        }
        return $res
    } catch {
        $res.Msg = ('强制删除异常: ' + $_.Exception.Message)
        return $res
    }
}
