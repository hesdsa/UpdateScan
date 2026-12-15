#Requires -Version 5.1
<#
.SYNOPSIS
    UpdateScan 更新扫描工具 - 交互菜单（通过双击 UpdateScan.cmd 打开）。
.DESCRIPTION
    提供：立即扫描 / 扫描并安装更新 / 注册或删除每日计划任务 / 修改运行时间 / 打开报告。
    本文件需保存为 UTF-8 with BOM 编码。
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Continue'
$base         = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$enginePath   = Join-Path $base 'Check-Updates.ps1'
$registerPath = Join-Path $base 'Register-DailyTask.ps1'
$configPath   = Join-Path $base 'config.ini'
$reportRoot   = Join-Path $env:USERPROFILE 'UpdateScan'
$taskName     = 'Daily-UpdateScan'

function Test-IsAdmin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# 统一配置模块：与扫描引擎、图形界面共用同一套读写，保存时保留全部字段
$configModule = Join-Path $base 'Config.ps1'
if (-not (Test-Path $configModule)) {
    throw "缺少配置模块: $configModule（请保持整个 UpdateScan 文件夹完整）"
}
. $configModule
# 共享模块：版本号与桌面快捷方式逻辑与引擎 / GUI 统一维护
$sharedModule = Join-Path $base 'UpdateScan.Shared.psm1'
if (Test-Path $sharedModule) { Import-Module $sharedModule -Force }
$version = if (Get-Command Get-UpdateScanVersion -ErrorAction SilentlyContinue) { Get-UpdateScanVersion } else { '2.3' }

function Read-Config {
    $c = Read-UpdateScanConfig -BaseDir $base
    return @{
        Time        = [string]$c.Time
        Excludes    = [string]$c.Excludes
        KeepDays    = [string]$c.KeepDays
        MaxParallel = [string]$c.MaxParallel
    }
}

function Write-Config {
    param([string]$Time, [string]$Excludes)
    # 只改这两个键；KeepDays / MaxParallel 以及图形界面负责的字段全部原样保留
    # （Save-UpdateScanConfig 内部为原子替换 + Mutex，文件被占用时会抛友好错误，这里兜一层提示）
    try {
        $null = Set-UpdateScanConfigValues -BaseDir $base -Values @{
            Time     = $Time
            Excludes = $Excludes
        }
        return $true
    } catch {
        Write-Host ('保存配置失败: {0}' -f $_.Exception.Message) -ForegroundColor Red
        return $false
    }
}

function Get-TaskBrief {
    $t = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if (-not $t) { return '未注册' }
    $info  = $t | Get-ScheduledTaskInfo
    $time  = '?'
    if ($t.Triggers.Count -gt 0 -and $t.Triggers[0].StartBoundary -match 'T(\d{2}:\d{2})') { $time = $Matches[1] }
    $extra = ''
    # 词边界匹配：路径里恰好含 "Install" 字样时不再误报"自动安装"
    if ($t.Actions.Count -gt 0 -and $t.Actions[0].Arguments -match '(^|\s)-Install(\s|$)') { $extra = '，自动安装' }
    return ('已注册（每天 {0}{1}，下次运行 {2:yyyy-MM-dd HH:mm}）' -f $time, $extra, $info.NextRunTime)
}

function Invoke-Scan {
    param([switch]$Install, [switch]$Interactive)
    if (-not (Test-Path $enginePath)) {
        Write-Host ("找不到引擎脚本: {0}" -f $enginePath) -ForegroundColor Red
        return
    }
    Write-Host ''
    if ($Install) {
        Write-Host '正在以管理员权限启动「扫描并安装更新」（请在弹出的授权窗口中确认）...'
        $argList = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Install' -f $enginePath
        try {
            Start-Process powershell.exe -ArgumentList $argList -Verb RunAs -Wait
            Write-Host '安装流程已结束（结果窗口已关闭，详情见最新报告）。' -ForegroundColor Green
        } catch {
            Write-Host '已取消（需要管理员授权）。' -ForegroundColor Yellow
        }
    } elseif ($Interactive) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $enginePath -Interactive
        $code = $LASTEXITCODE
        Write-Host ''
        switch ($code) {
            0     { Write-Host '交互扫描完成：没有发现可用更新。' -ForegroundColor Green }
            1     { Write-Host '交互扫描完成：结果已保存到报告目录。' -ForegroundColor Yellow }
            default { Write-Host ('交互扫描完成但有错误（退出码 {0}），详见报告目录中的 Scan.log。' -f $code) -ForegroundColor Red }
        }
    } else {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $enginePath
        $code = $LASTEXITCODE
        Write-Host ''
        switch ($code) {
            0     { Write-Host '扫描完成：没有发现可用更新。' -ForegroundColor Green }
            1     { Write-Host '扫描完成：发现可用更新，明细见上方与报告目录。' -ForegroundColor Yellow }
            default { Write-Host ('扫描完成但有错误（退出码 {0}），详见报告目录中的 Scan.log。' -f $code) -ForegroundColor Red }
        }
    }
}

function New-DesktopShortcut {
    # 与 GUI 共用同一份快捷方式逻辑（指向 wscript + UpdateScan.vbs：双击不出现任何终端窗口）
    if (Get-Command New-UpdateScanDesktopShortcut -ErrorAction SilentlyContinue) {
        $r = New-UpdateScanDesktopShortcut -BaseDir $base -Force
        if ($r.Ok) {
            Write-Host ("已创建桌面快捷方式: {0}" -f $r.Path) -ForegroundColor Green
            Write-Host '以后双击它即可直接打开图形界面，不会出现终端窗口。' -ForegroundColor Green
        } else {
            Write-Host ("创建失败: {0}" -f $r.Error) -ForegroundColor Red
        }
        return
    }
    # 共享模块缺失时的兜底实现
    $vbs = Join-Path $base 'UpdateScan.vbs'
    if (-not (Test-Path $vbs)) {
        Write-Host ("找不到无窗口启动器: {0}" -f $vbs) -ForegroundColor Red
        return
    }
    $lnkPath = Join-Path ([Environment]::GetFolderPath('Desktop')) 'UpdateScan.lnk'
    $ws  = New-Object -ComObject WScript.Shell
    $lnk = $ws.CreateShortcut($lnkPath)
    $lnk.TargetPath       = Join-Path $env:SystemRoot 'System32\wscript.exe'
    $lnk.Arguments        = '"' + $vbs + '"'
    $lnk.WorkingDirectory = $base
    $lnk.Description      = 'UpdateScan 软件与驱动更新管家（图形界面）'
    $iconPath = Join-Path $base 'UpdateScan.ico'
    if (Test-Path $iconPath) { $lnk.IconLocation = ('{0},0' -f $iconPath) }
    $lnk.Save()
    Write-Host ("已创建桌面快捷方式: {0}" -f $lnkPath) -ForegroundColor Green
}

function Invoke-Register {
    param([switch]$Install, [string]$Time)
    if (-not $Time) { $Time = $cfg.Time }
    if (-not (Test-Path $registerPath)) {
        Write-Host ("找不到注册脚本: {0}" -f $registerPath) -ForegroundColor Red
        return
    }
    Write-Host ''
    if ($Install) {
        Write-Host ('正在以管理员权限注册计划任务（每天 {0}，检查并自动安装）...' -f $Time)
        $argList = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Time {1} -Install' -f $registerPath, $Time
        try {
            Start-Process powershell.exe -ArgumentList $argList -Verb RunAs -Wait
            Write-Host '注册流程已结束。' -ForegroundColor Green
        } catch {
            Write-Host '已取消（需要管理员授权）。' -ForegroundColor Yellow
        }
    } else {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $registerPath -Time $Time
    }
}

$cfg = Read-Config

while ($true) {
    Clear-Host
    Write-Host ('================  UpdateScan 更新扫描工具  v{0}  ================' -f $version)
    Write-Host ('电脑: {0}  |  用户: {1}  |  管理员模式: {2}' -f $env:COMPUTERNAME, $env:USERNAME, (Test-IsAdmin))
    Write-Host ('每日计划任务: {0}' -f (Get-TaskBrief))
    Write-Host ('配置的运行时间: {0}（菜单 6 修改）  |  不更新: {1}（菜单 9 修改）' -f $cfg.Time, $cfg.Excludes)
    Write-Host ('报告保留 {0} 天  |  并发升级 {1} 路  |  配置: {2}' -f $cfg.KeepDays, $cfg.MaxParallel, $configPath)
    Write-Host ''
    Write-Host '  1. 立即扫描（仅检查，生成报告）'
    Write-Host '  2. 立即扫描并安装更新（需管理员授权）'
    Write-Host '  3. 注册 / 重新注册每日计划任务（仅检查，按配置时间）'
    Write-Host '  4. 注册每日计划任务并自动安装（需管理员授权）'
    Write-Host '  5. 删除每日计划任务'
    Write-Host '  6. 修改每日运行时间'
    Write-Host '  7. 打开报告文件夹'
    Write-Host '  8. 创建桌面快捷方式'
    Write-Host '  9. 设置不更新的软件（排除关键词，如 zemax;cad）'
    Write-Host ' 10. 查看最新扫描摘要'
    Write-Host ' 11. 查看最近 14 天更新趋势'
    Write-Host ' 12. 扫描并自选要更新的项目（推荐：先看配置与清单再按编号勾选）'
    Write-Host ' 13. 查看本机电脑配置与驱动原厂通道画像'
    Write-Host '  0. 退出'
    Write-Host ''
    $choice = (Read-Host '请输入编号后回车').Trim()

    switch ($choice) {
        '1' { Invoke-Scan }
        '2' { Invoke-Scan -Install }
        '3' { Invoke-Register -Time $cfg.Time }
        '4' { Invoke-Register -Install -Time $cfg.Time }
        '5' {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $registerPath -Remove
            # 任务若以管理员权限注册，普通权限删不掉：询问是否提权重试
            if ($LASTEXITCODE -ne 0 -and (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) -and -not (Test-IsAdmin)) {
                $a = Read-Host '删除失败（可能需要管理员权限）。以管理员身份重试？[Y/N]'
                if ($a -match '^[Yy]') {
                    try {
                        Start-Process powershell.exe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Remove' -f $registerPath) -Verb RunAs -Wait
                        Write-Host '删除流程已结束。' -ForegroundColor Green
                    } catch {
                        Write-Host '已取消（需要管理员授权）。' -ForegroundColor Yellow
                    }
                }
            }
        }
        '6' {
            $t = (Read-Host '请输入每日运行时间（HH:mm，例如 10:00）').Trim()
            if ($t -match '^([01]?\d|2[0-3]):[0-5]\d$') {
                $cfg.Time = $t
                if (Write-Config -Time $cfg.Time -Excludes $cfg.Excludes) {
                    Write-Host ('已保存：每日 {0}。若计划任务已注册，请用菜单 3 重新注册以生效。' -f $t) -ForegroundColor Green
                }
            } else {
                Write-Host '时间格式不正确（应为 24 小时制 HH:mm，如 10:00、23:30）。' -ForegroundColor Red
            }
            Start-Sleep -Seconds 2
        }
        '9' {
            Write-Host ('当前排除关键词: {0}' -f $cfg.Excludes)
            Write-Host '软件名称或包 ID 包含其中任一关键词（不区分大小写）即不检查升级，多个用分号分隔；直接回车保持不变，输入 none 清空。'
            $v = (Read-Host '新的排除关键词').Trim()
            if ($v -eq '') {
                Write-Host '未修改。'
            } elseif ($v -eq 'none') {
                $cfg.Excludes = ''
                if (Write-Config -Time $cfg.Time -Excludes '') {
                    Write-Host '已清空：所有软件都会检查升级。' -ForegroundColor Green
                }
            } else {
                $cfg.Excludes = $v
                if (Write-Config -Time $cfg.Time -Excludes $v) {
                    Write-Host ('已保存：{0}' -f $v) -ForegroundColor Green
                }
            }
            Start-Sleep -Seconds 2
        }
        '7' {
            if (-not (Test-Path $reportRoot)) { New-Item -ItemType Directory -Path $reportRoot -Force | Out-Null }
            Start-Process explorer.exe $reportRoot
        }
        '8' { New-DesktopShortcut }
        '10' {
            $s = Join-Path $reportRoot '最新摘要.txt'
            if (Test-Path $s) {
                Write-Host ''
                Get-Content $s -Encoding UTF8 | ForEach-Object { Write-Host $_ }
            } else {
                Write-Host '还没有扫描摘要，请先运行一次扫描（菜单 1）。' -ForegroundColor Yellow
            }
        }
        '11' {
            $h = Join-Path $reportRoot 'history.csv'
            if (Test-Path $h) {
                Write-Host ''
                Import-Csv $h -Encoding UTF8 | Select-Object -Last 14 |
                    Format-Table 时间, 待升应用, Win更新, 组件待更, 需重启, 执行安装, 耗时秒, 有错误 -AutoSize | Out-String -Width 120 | Write-Host
            } else {
                Write-Host '还没有历史记录，跑一次扫描（菜单 1）后生成。' -ForegroundColor Yellow
            }
        }
        '12' { Invoke-Scan -Interactive }
        '13' {
            Write-Host ''
            if (Get-Command Get-USSystemProfile -ErrorAction SilentlyContinue) {
                $prof = Get-USSystemProfile
                Write-Host (Format-USSystemProfileText -Profile $prof) -ForegroundColor Cyan
            } else {
                Write-Host '未加载硬件画像模块。' -ForegroundColor Yellow
            }
        }
        '0' { return }
        default { }
    }

    Write-Host ''
    Read-Host '按回车返回菜单' | Out-Null
}
